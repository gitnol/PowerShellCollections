#Requires -Version 5.1
<#
.SYNOPSIS
    NetTop 1.1 - zeigt live, welche Programme und welche Ziel-IPs wie viele Daten senden und empfangen.

.DESCRIPTION
    Nutzt die Windows-Ereignisablaufverfolgung (ETW, Provider Microsoft-Windows-Kernel-Network)
    und summiert die Netzwerk-Bytes pro Prozess und pro Gegenstelle (Remote-IP). Angezeigt werden:
      1. Top-N Programme seit Start und im gleitenden Zeitfenster (Standard: letzte 10 Minuten)
      2. Top-N Ziel-IPs seit Start und im gleitenden Zeitfenster, je mit den haeufigsten
         Ports und den beteiligten Prozessen

    Hinweis zu "System": Kernel-Treiber (SMB-Client/-Server, NFS, iSCSI, ICS/Hotspot-Freigabe usw.)
    senden und empfangen unter dem Prozess "System" (PID 4). Welches Programm dahinter steckt, sieht
    man nicht, wohl aber Gegenstelle und Port (zum Beispiel 445 = SMB).

    Es werden keine Pakete mitgeschnitten und keine Inhalte gelesen, nur Prozess-ID, Adressen, Ports
    und Byte-Anzahl. Es werden keine Dateien geschrieben (ausser optional -CsvPfad) und keine
    Netzwerkverbindungen aufgebaut (ausser optional -DnsAufloesen).
    Loopback-Verkehr (127.0.0.1, ::1) wird immer ausgeblendet.
    Erfasst werden TCP und UDP (IPv4 und IPv6), gezaehlt werden Nutzdaten ohne Header.

.PARAMETER FensterMinuten
    Laenge des gleitenden Zeitfensters in Minuten (1-60, Standard 10).

.PARAMETER AktualisierungSekunden
    Wie oft die Anzeige aktualisiert wird (1-60, Standard 5).

.PARAMETER AnzahlZeilen
    Anzahl der Eintraege pro Rangliste (3-50, Standard 10).

.PARAMETER Ansicht
    Startansicht: Programme, Ziele oder Beides. Im laufenden Betrieb umschaltbar mit den Tasten
    1 (Programme), 2 (Ziele), 3 (Beides). Mit Q wird beendet.

.PARAMETER NurOeffentlich
    Zaehlt nur Verkehr mit oeffentlichen Internet-Adressen (kein LAN, kein VPN in private Netze).
    Ohne den Schalter wird jeder Nicht-Loopback-Verkehr gezaehlt (auch Verkehr durch ein VPN).

.PARAMETER DnsAufloesen
    Loest die Top-Ziel-IPs per Reverse-DNS (PTR) in Namen auf. Das sendet DNS-Anfragen mit den
    Ziel-IPs an den konfigurierten DNS-Server, daher nur auf Wunsch. Ergebnisse werden zwischengespeichert.

.PARAMETER CsvPfad
    Optional: schreibt beim Beenden das Ergebnis als CSV (Programme) und zusaetzlich eine zweite Datei
    mit dem Namenszusatz _ziele (Ziel-IPs). Die Dateien duerfen noch nicht existieren.

.EXAMPLE
    .\Show-NetTop.ps1
    Startet die Anzeige mit Standardwerten (Top 10, Fenster 10 Minuten, Ansicht Programme).

.EXAMPLE
    .\Show-NetTop.ps1 -Ansicht Ziele -DnsAufloesen

.EXAMPLE
    .\Show-NetTop.ps1 -NurOeffentlich -FensterMinuten 5 -CsvPfad C:\Temp\nettop.csv

.NOTES
    Muss als Administrator in einer 64-Bit-PowerShell laufen (ETW-Kernel-Session).
    Beenden mit Q oder Strg+C, die ETW-Session wird dabei sauber gestoppt.
    Ports/Prozesse in der Ziel-Ansicht beziehen sich auf die Gesamtzeit seit Start.
#>
[CmdletBinding()]
param(
    [ValidateRange(1, 60)]
    [int]$FensterMinuten = 10,

    [ValidateRange(1, 60)]
    [int]$AktualisierungSekunden = 5,

    [ValidateRange(3, 50)]
    [int]$AnzahlZeilen = 10,

    [ValidateSet('Programme', 'Ziele', 'Beides')]
    [string]$Ansicht = 'Programme',

    [switch]$NurOeffentlich,

    [switch]$DnsAufloesen,

    [string]$CsvPfad
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$SessionName = 'NetTopSession'
$BucketSekunden = 10

# ---------------------------------------------------------------------------
# Voraussetzungen pruefen
# ---------------------------------------------------------------------------
$identitaet = [Security.Principal.WindowsIdentity]::GetCurrent()
$prinzipal = New-Object Security.Principal.WindowsPrincipal($identitaet)
if (-not $prinzipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'NetTop braucht Administratorrechte (ETW-Session). Bitte PowerShell als Administrator starten.'
}
if (-not [Environment]::Is64BitProcess) {
    throw 'NetTop braucht eine 64-Bit-PowerShell.'
}

$CsvVoll = $null
$CsvZieleVoll = $null
if ($CsvPfad) {
    $CsvVoll = [IO.Path]::GetFullPath($CsvPfad)
    if ([IO.Path]::GetExtension($CsvVoll) -ne '.csv') {
        throw 'CsvPfad muss auf .csv enden.'
    }
    $csvOrdner = Split-Path -Parent $CsvVoll
    if (-not (Test-Path -LiteralPath $csvOrdner -PathType Container)) {
        throw 'Der Ordner fuer CsvPfad existiert nicht.'
    }
    $CsvZieleVoll = Join-Path $csvOrdner ([IO.Path]::GetFileNameWithoutExtension($CsvVoll) + '_ziele.csv')
    if ((Test-Path -LiteralPath $CsvVoll) -or (Test-Path -LiteralPath $CsvZieleVoll)) {
        throw 'Eine der CSV-Zieldateien existiert bereits. Es wird nichts ueberschrieben.'
    }
}

# ---------------------------------------------------------------------------
# ETW-Consumer (C#), keine externen Abhaengigkeiten
# ---------------------------------------------------------------------------
$CSharp = @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Net;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public class NetTopRowV2
{
    public uint Pid;
    public string Name;
    public long TotalSent;
    public long TotalRecv;
    public long WinSent;
    public long WinRecv;
}

public class NetTopIpRowV2
{
    public string Ip;
    public long TotalSent;
    public long TotalRecv;
    public long WinSent;
    public long WinRecv;
    public string Ports;
    public string Procs;
}

public static class NetTopMonitorV2
{
    // ---- Konstanten ----
    static readonly Guid KernelNetwork = new Guid("7dd42a49-5329-4832-8dfd-43d979153a88");
    static readonly DateTime Epoch = new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc);
    const uint EVENT_TRACE_REAL_TIME_MODE = 0x00000100;
    const uint PROCESS_TRACE_MODE_REAL_TIME = 0x00000100;
    const uint PROCESS_TRACE_MODE_EVENT_RECORD = 0x10000000;
    const uint WNODE_FLAG_TRACED_GUID = 0x00020000;
    const uint EVENT_TRACE_CONTROL_STOP = 1;
    const uint ERROR_ALREADY_EXISTS = 183;
    const ulong INVALID_HANDLE = 0xFFFFFFFFFFFFFFFF;
    const int MaxIps = 20000;
    const int MaxPortsPerIp = 32;
    const int MaxPidsPerIp = 16;

    // ---- native Strukturen ----
    [StructLayout(LayoutKind.Sequential)]
    struct WNODE_HEADER
    {
        public uint BufferSize;
        public uint ProviderId;
        public ulong HistoricalContext;
        public long TimeStamp;
        public Guid Guid;
        public uint ClientContext;
        public uint Flags;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct EVENT_TRACE_PROPERTIES
    {
        public WNODE_HEADER Wnode;
        public uint BufferSize;
        public uint MinimumBuffers;
        public uint MaximumBuffers;
        public uint MaximumFileSize;
        public uint LogFileMode;
        public uint FlushTimer;
        public uint EnableFlags;
        public int AgeLimit;
        public uint NumberOfBuffers;
        public uint FreeBuffers;
        public uint EventsLost;
        public uint BuffersWritten;
        public uint LogBuffersLost;
        public uint RealTimeBuffersLost;
        public IntPtr LoggerThreadId;
        public uint LogFileNameOffset;
        public uint LoggerNameOffset;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct EVENT_TRACE
    {
        public ushort Size;
        public ushort FieldTypeFlags;
        public uint Version;
        public uint ThreadId;
        public uint ProcessId;
        public long TimeStamp;
        public Guid Guid;
        public ulong ProcessorTime;
        public uint InstanceId;
        public uint ParentInstanceId;
        public Guid ParentGuid;
        public IntPtr MofData;
        public uint MofLength;
        public uint ClientContext;
    }

    [StructLayout(LayoutKind.Sequential, Size = 172)]
    struct TZINFO
    {
        public byte B;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct TRACE_LOGFILE_HEADER
    {
        public uint BufferSize;
        public uint Version;
        public uint ProviderVersion;
        public uint NumberOfProcessors;
        public long EndTime;
        public uint TimerResolution;
        public uint MaximumFileSize;
        public uint LogFileMode;
        public uint BuffersWritten;
        public Guid LogInstanceGuid;
        public IntPtr LoggerName;
        public IntPtr LogFileName;
        public TZINFO TimeZone;
        public long BootTime;
        public long PerfFreq;
        public long StartTime;
        public uint ReservedFlags;
        public uint BuffersLost;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct EVENT_TRACE_LOGFILE
    {
        public IntPtr LogFileName;
        public IntPtr LoggerName;
        public long CurrentTime;
        public uint BuffersRead;
        public uint ProcessTraceMode;
        public EVENT_TRACE CurrentEvent;
        public TRACE_LOGFILE_HEADER LogfileHeader;
        public IntPtr BufferCallback;
        public uint BufferSize;
        public uint Filled;
        public uint EventsLost;
        public IntPtr EventRecordCallback;
        public uint IsKernelTrace;
        public IntPtr Context;
    }

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    delegate void EventRecordCallback(IntPtr eventRecord);

    // ---- native Funktionen ----
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    static extern uint StartTraceW(out ulong handle, string name, IntPtr props);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    static extern uint ControlTraceW(ulong handle, string name, IntPtr props, uint code);

    [DllImport("advapi32.dll", ExactSpelling = true)]
    static extern uint EnableTraceEx2(ulong handle, ref Guid provider, uint control, byte level,
                                      ulong matchAny, ulong matchAll, uint timeout, IntPtr parameters);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
    static extern ulong OpenTraceW(ref EVENT_TRACE_LOGFILE logfile);

    [DllImport("advapi32.dll", ExactSpelling = true)]
    static extern uint ProcessTrace(ulong[] handles, uint count, IntPtr start, IntPtr end);

    [DllImport("advapi32.dll", ExactSpelling = true)]
    static extern uint CloseTrace(ulong handle);

    // ---- Zustand ----
    class Entry
    {
        public string Name;
        public long TotalSent;
        public long TotalRecv;
        public long[] Sent;
        public long[] Recv;
        public long[] Stamp;
    }

    class IpEntry
    {
        public bool V6;
        public uint Key4;
        public Guid Key6;
        public long TotalSent;
        public long TotalRecv;
        public long[] Sent;
        public long[] Recv;
        public long[] Stamp;
        public Dictionary<ushort, long> Ports = new Dictionary<ushort, long>();
        public Dictionary<uint, long> Pids = new Dictionary<uint, long>();
    }

    class Tmp
    {
        public IpEntry E;
        public long TS;
        public long TR;
        public long WS;
        public long WR;
    }

    static readonly Dictionary<uint, Entry> Map = new Dictionary<uint, Entry>();
    static readonly Dictionary<uint, IpEntry> Ips4 = new Dictionary<uint, IpEntry>();
    static readonly Dictionary<Guid, IpEntry> Ips6 = new Dictionary<Guid, IpEntry>();
    static readonly object Sync = new object();
    static Dictionary<uint, bool> Local4 = new Dictionary<uint, bool>();
    static Dictionary<Guid, bool> Local6 = new Dictionary<Guid, bool>();
    static int Buckets;
    static int BucketSec;
    static bool OnlyPublic;
    static long eventCount;
    static long ipOverflow;
    static ulong session;
    static ulong traceHandle;
    static string sessionNameStr;
    static IntPtr loggerNamePtr = IntPtr.Zero;
    static Thread worker;
    static EventRecordCallback cb;

    public static long Events
    {
        get { return Interlocked.Read(ref eventCount); }
    }

    public static long IpOverflow
    {
        get { return Interlocked.Read(ref ipOverflow); }
    }

    static long NowSec()
    {
        return (long)(DateTime.UtcNow - Epoch).TotalSeconds;
    }

    // Eigene Adressen der lokalen Netzwerkadapter, damit die Gegenstelle sicher erkannt wird.
    public static void SetLocalAddresses(string[] ips)
    {
        Dictionary<uint, bool> v4 = new Dictionary<uint, bool>();
        Dictionary<Guid, bool> v6 = new Dictionary<Guid, bool>();
        if (ips != null)
        {
            foreach (string s in ips)
            {
                IPAddress a;
                if (!IPAddress.TryParse(s, out a)) { continue; }
                byte[] b = a.GetAddressBytes();
                if (b.Length == 4)
                {
                    uint k = (uint)b[0] | ((uint)b[1] << 8) | ((uint)b[2] << 16) | ((uint)b[3] << 24);
                    v4[k] = true;
                }
                else if (b.Length == 16)
                {
                    v6[new Guid(b)] = true;
                }
            }
        }
        Local4 = v4;
        Local6 = v6;
    }

    static IntPtr AllocProps(string name, out int total)
    {
        int baseSize = Marshal.SizeOf(typeof(EVENT_TRACE_PROPERTIES));
        total = baseSize + 2048;
        IntPtr p = Marshal.AllocHGlobal(total);
        byte[] zero = new byte[total];
        Marshal.Copy(zero, 0, p, total);

        EVENT_TRACE_PROPERTIES pr = new EVENT_TRACE_PROPERTIES();
        pr.Wnode.BufferSize = (uint)total;
        pr.Wnode.Flags = WNODE_FLAG_TRACED_GUID;
        pr.Wnode.ClientContext = 1;
        pr.BufferSize = 64;
        pr.MinimumBuffers = 8;
        pr.MaximumBuffers = 64;
        pr.LogFileMode = EVENT_TRACE_REAL_TIME_MODE;
        pr.LoggerNameOffset = (uint)baseSize;
        Marshal.StructureToPtr(pr, p, false);

        byte[] nb = Encoding.Unicode.GetBytes(name + "\0");
        Marshal.Copy(nb, 0, new IntPtr(p.ToInt64() + baseSize), nb.Length);
        return p;
    }

    public static void Start(int windowMinutes, int bucketSeconds, bool onlyPublic, string sessionName)
    {
        if (session != 0) { throw new InvalidOperationException("Bereits gestartet."); }
        if (sessionName == null || sessionName.Length == 0 || sessionName.Length > 100)
        {
            throw new ArgumentException("Ungueltiger Sitzungsname.");
        }

        BucketSec = bucketSeconds;
        Buckets = (windowMinutes * 60) / bucketSeconds;
        OnlyPublic = onlyPublic;
        sessionNameStr = sessionName;
        cb = new EventRecordCallback(OnEvent);

        ulong h = 0;
        uint rc = 0;
        for (int attempt = 0; attempt < 2; attempt++)
        {
            int total;
            IntPtr props = AllocProps(sessionName, out total);
            try { rc = StartTraceW(out h, sessionName, props); }
            finally { Marshal.FreeHGlobal(props); }

            if (rc == ERROR_ALREADY_EXISTS && attempt == 0)
            {
                // Rest einer frueheren, abgebrochenen Sitzung beenden
                IntPtr p2 = AllocProps(sessionName, out total);
                try { ControlTraceW(0, sessionName, p2, EVENT_TRACE_CONTROL_STOP); }
                finally { Marshal.FreeHGlobal(p2); }
                continue;
            }
            break;
        }
        if (rc != 0) { throw new Win32Exception((int)rc, "StartTrace fehlgeschlagen"); }
        session = h;

        Guid g = KernelNetwork;
        rc = EnableTraceEx2(session, ref g, 1, 5, ulong.MaxValue, 0, 0, IntPtr.Zero);
        if (rc != 0)
        {
            Stop();
            throw new Win32Exception((int)rc, "EnableTraceEx2 fehlgeschlagen");
        }

        EVENT_TRACE_LOGFILE lf = new EVENT_TRACE_LOGFILE();
        loggerNamePtr = Marshal.StringToHGlobalUni(sessionName);
        lf.LoggerName = loggerNamePtr;
        lf.ProcessTraceMode = PROCESS_TRACE_MODE_REAL_TIME | PROCESS_TRACE_MODE_EVENT_RECORD;
        lf.EventRecordCallback = Marshal.GetFunctionPointerForDelegate(cb);

        ulong th = OpenTraceW(ref lf);
        if (th == INVALID_HANDLE)
        {
            int err = Marshal.GetLastWin32Error();
            Stop();
            throw new Win32Exception(err, "OpenTrace fehlgeschlagen");
        }
        traceHandle = th;

        ulong[] handles = new ulong[] { th };
        worker = new Thread(delegate () { ProcessTrace(handles, 1, IntPtr.Zero, IntPtr.Zero); });
        worker.IsBackground = true;
        worker.Start();
    }

    public static void Stop()
    {
        if (session != 0)
        {
            int total;
            IntPtr p = AllocProps(sessionNameStr, out total);
            try { ControlTraceW(session, sessionNameStr, p, EVENT_TRACE_CONTROL_STOP); }
            finally { Marshal.FreeHGlobal(p); }
            session = 0;
        }
        if (traceHandle != 0 && traceHandle != INVALID_HANDLE)
        {
            CloseTrace(traceHandle);
            traceHandle = 0;
        }
        if (worker != null)
        {
            worker.Join(5000);
            worker = null;
        }
        if (loggerNamePtr != IntPtr.Zero)
        {
            Marshal.FreeHGlobal(loggerNamePtr);
            loggerNamePtr = IntPtr.Zero;
        }
    }

    // ---- Ereignisverarbeitung (laeuft im ETW-Thread, bewusst schlank) ----
    static void OnEvent(IntPtr rec)
    {
        try
        {
            int id = (ushort)Marshal.ReadInt16(rec, 40);   // EVENT_HEADER.EventDescriptor.Id
            bool send = false;
            bool v6 = false;
            switch (id)
            {
                case 10: case 42: send = true;  v6 = false; break;   // TCP/UDP senden IPv4
                case 11: case 43: send = false; v6 = false; break;   // TCP/UDP empfangen IPv4
                case 26: case 58: send = true;  v6 = true;  break;   // TCP/UDP senden IPv6
                case 27: case 59: send = false; v6 = true;  break;   // TCP/UDP empfangen IPv6
                default: return;
            }

            int len = (ushort)Marshal.ReadInt16(rec, 86);  // EVENT_RECORD.UserDataLength
            IntPtr ud = Marshal.ReadIntPtr(rec, 96);       // EVENT_RECORD.UserData (x64)
            int need = v6 ? 44 : 20;
            if (ud == IntPtr.Zero || len < need) { return; }

            uint pid = (uint)Marshal.ReadInt32(ud, 0);
            uint size = (uint)Marshal.ReadInt32(ud, 4);
            if (!Relevant(ud, v6)) { return; }

            Add(pid, size, send);
            AddRemote(ud, v6, pid, size, send);
        }
        catch (Exception)
        {
            // Ein fehlerhaftes Ereignis darf den Consumer nie beenden.
        }
    }

    static bool IsPublic4(int b0, int b1)
    {
        if (b0 == 0 || b0 == 10 || b0 == 127 || b0 >= 224) { return false; }
        if (b0 == 172 && b1 >= 16 && b1 <= 31) { return false; }
        if (b0 == 192 && b1 == 168) { return false; }
        if (b0 == 169 && b1 == 254) { return false; }
        if (b0 == 100 && b1 >= 64 && b1 <= 127) { return false; }
        return true;
    }

    static bool IsLoop6(IntPtr ud, int off)
    {
        for (int i = 0; i < 15; i++)
        {
            if (Marshal.ReadByte(ud, off + i) != 0) { return false; }
        }
        return Marshal.ReadByte(ud, off + 15) == 1;
    }

    static bool Relevant(IntPtr ud, bool v6)
    {
        if (!v6)
        {
            int d0 = Marshal.ReadByte(ud, 8);
            int s0 = Marshal.ReadByte(ud, 12);
            if (d0 == 127 || s0 == 127) { return false; }
            if (!OnlyPublic) { return true; }
            return IsPublic4(d0, Marshal.ReadByte(ud, 9)) || IsPublic4(s0, Marshal.ReadByte(ud, 13));
        }
        if (IsLoop6(ud, 8) || IsLoop6(ud, 24)) { return false; }
        if (!OnlyPublic) { return true; }
        return (Marshal.ReadByte(ud, 8) & 0xE0) == 0x20 || (Marshal.ReadByte(ud, 24) & 0xE0) == 0x20;
    }

    static string NameOf(uint pid)
    {
        if (pid == 0) { return "Idle/Kernel"; }
        if (pid == 4) { return "System"; }
        try
        {
            using (Process p = Process.GetProcessById((int)pid)) { return p.ProcessName; }
        }
        catch (Exception)
        {
            return "PID " + pid + " (beendet)";
        }
    }

    static void Add(uint pid, uint size, bool send)
    {
        long ab = NowSec() / BucketSec;
        int idx = (int)(ab % Buckets);
        lock (Sync)
        {
            Entry e;
            if (!Map.TryGetValue(pid, out e))
            {
                e = new Entry();
                e.Name = NameOf(pid);
                e.Sent = new long[Buckets];
                e.Recv = new long[Buckets];
                e.Stamp = new long[Buckets];
                Map[pid] = e;
            }
            if (e.Stamp[idx] != ab)
            {
                e.Stamp[idx] = ab;
                e.Sent[idx] = 0;
                e.Recv[idx] = 0;
            }
            if (send) { e.TotalSent += size; e.Sent[idx] += size; }
            else { e.TotalRecv += size; e.Recv[idx] += size; }
        }
        Interlocked.Increment(ref eventCount);
    }

    static ushort Swap(ushort v)
    {
        return (ushort)((v >> 8) | (v << 8));
    }

    static IpEntry NewIp()
    {
        IpEntry e = new IpEntry();
        e.Sent = new long[Buckets];
        e.Recv = new long[Buckets];
        e.Stamp = new long[Buckets];
        return e;
    }

    static void BumpIp(IpEntry e, uint pid, uint size, bool send, ushort port, long ab, int idx)
    {
        if (e.Stamp[idx] != ab)
        {
            e.Stamp[idx] = ab;
            e.Sent[idx] = 0;
            e.Recv[idx] = 0;
        }
        if (send) { e.TotalSent += size; e.Sent[idx] += size; }
        else { e.TotalRecv += size; e.Recv[idx] += size; }

        long v;
        if (e.Ports.TryGetValue(port, out v)) { e.Ports[port] = v + size; }
        else if (e.Ports.Count < MaxPortsPerIp) { e.Ports[port] = size; }

        if (e.Pids.TryGetValue(pid, out v)) { e.Pids[pid] = v + size; }
        else if (e.Pids.Count < MaxPidsPerIp) { e.Pids[pid] = size; }
    }

    // Gegenstelle (Remote-IP und Port) bestimmen und aufsummieren.
    // Die lokale Adresse wird anhand der Adapter-Adressen erkannt. Ist keine Seite lokal,
    // gilt beim Senden die Ziel-Adresse, beim Empfangen die Quell-Adresse als Gegenstelle.
    static void AddRemote(IntPtr ud, bool v6, uint pid, uint size, bool send)
    {
        int portOff = v6 ? 40 : 16;
        ushort dport = Swap((ushort)Marshal.ReadInt16(ud, portOff));
        ushort sport = Swap((ushort)Marshal.ReadInt16(ud, portOff + 2));
        long ab = NowSec() / BucketSec;
        int idx = (int)(ab % Buckets);

        if (!v6)
        {
            uint d = (uint)Marshal.ReadInt32(ud, 8);
            uint s = (uint)Marshal.ReadInt32(ud, 12);
            Dictionary<uint, bool> loc = Local4;
            bool dl = loc.ContainsKey(d);
            bool sl = loc.ContainsKey(s);
            if (dl && sl) { return; }
            uint remote;
            ushort port;
            if (dl) { remote = s; port = sport; }
            else if (sl) { remote = d; port = dport; }
            else if (send) { remote = d; port = dport; }
            else { remote = s; port = sport; }

            lock (Sync)
            {
                IpEntry e;
                if (!Ips4.TryGetValue(remote, out e))
                {
                    if (Ips4.Count + Ips6.Count >= MaxIps) { Interlocked.Increment(ref ipOverflow); return; }
                    e = NewIp();
                    e.V6 = false;
                    e.Key4 = remote;
                    Ips4[remote] = e;
                }
                BumpIp(e, pid, size, send, port, ab, idx);
            }
        }
        else
        {
            byte[] db = new byte[16];
            byte[] sb = new byte[16];
            Marshal.Copy(new IntPtr(ud.ToInt64() + 8), db, 0, 16);
            Marshal.Copy(new IntPtr(ud.ToInt64() + 24), sb, 0, 16);
            Guid dg = new Guid(db);
            Guid sg = new Guid(sb);
            Dictionary<Guid, bool> loc6 = Local6;
            bool dl6 = loc6.ContainsKey(dg);
            bool sl6 = loc6.ContainsKey(sg);
            if (dl6 && sl6) { return; }
            Guid remote6;
            ushort port6;
            if (dl6) { remote6 = sg; port6 = sport; }
            else if (sl6) { remote6 = dg; port6 = dport; }
            else if (send) { remote6 = dg; port6 = dport; }
            else { remote6 = sg; port6 = sport; }

            lock (Sync)
            {
                IpEntry e6;
                if (!Ips6.TryGetValue(remote6, out e6))
                {
                    if (Ips4.Count + Ips6.Count >= MaxIps) { Interlocked.Increment(ref ipOverflow); return; }
                    e6 = NewIp();
                    e6.V6 = true;
                    e6.Key6 = remote6;
                    Ips6[remote6] = e6;
                }
                BumpIp(e6, pid, size, send, port6, ab, idx);
            }
        }
    }

    // ---- Auswertung ----
    public static NetTopRowV2[] Snapshot()
    {
        long nowB = NowSec() / BucketSec;
        long minB = nowB - Buckets + 1;
        List<NetTopRowV2> list = new List<NetTopRowV2>();
        lock (Sync)
        {
            foreach (KeyValuePair<uint, Entry> kv in Map)
            {
                Entry e = kv.Value;
                long ws = 0;
                long wr = 0;
                for (int i = 0; i < Buckets; i++)
                {
                    if (e.Stamp[i] >= minB) { ws += e.Sent[i]; wr += e.Recv[i]; }
                }
                NetTopRowV2 r = new NetTopRowV2();
                r.Pid = kv.Key;
                r.Name = e.Name;
                r.TotalSent = e.TotalSent;
                r.TotalRecv = e.TotalRecv;
                r.WinSent = ws;
                r.WinRecv = wr;
                list.Add(r);
            }
        }
        return list.ToArray();
    }

    static Tmp MakeTmp(IpEntry e, long minB)
    {
        Tmp t = new Tmp();
        t.E = e;
        t.TS = e.TotalSent;
        t.TR = e.TotalRecv;
        for (int i = 0; i < Buckets; i++)
        {
            if (e.Stamp[i] >= minB) { t.WS += e.Sent[i]; t.WR += e.Recv[i]; }
        }
        return t;
    }

    static string TopPorts(IpEntry e)
    {
        List<KeyValuePair<ushort, long>> l = new List<KeyValuePair<ushort, long>>(e.Ports);
        l.Sort(delegate (KeyValuePair<ushort, long> a, KeyValuePair<ushort, long> b) { return b.Value.CompareTo(a.Value); });
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < l.Count && i < 3; i++)
        {
            if (i > 0) { sb.Append(","); }
            sb.Append(l[i].Key);
        }
        return sb.ToString();
    }

    static string TopProcs(IpEntry e)
    {
        Dictionary<string, long> byName = new Dictionary<string, long>();
        long sum = 0;
        foreach (KeyValuePair<uint, long> kv in e.Pids)
        {
            string n;
            Entry pe;
            if (Map.TryGetValue(kv.Key, out pe)) { n = pe.Name; } else { n = "PID " + kv.Key; }
            long cur;
            byName.TryGetValue(n, out cur);
            byName[n] = cur + kv.Value;
            sum += kv.Value;
        }
        List<KeyValuePair<string, long>> l = new List<KeyValuePair<string, long>>(byName);
        l.Sort(delegate (KeyValuePair<string, long> a, KeyValuePair<string, long> b) { return b.Value.CompareTo(a.Value); });
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < l.Count && i < 2; i++)
        {
            if (i > 0) { sb.Append(", "); }
            long pct = sum > 0 ? (100 * l[i].Value) / sum : 0;
            sb.Append(l[i].Key).Append(" ").Append(pct).Append("%");
        }
        return sb.ToString();
    }

    static NetTopIpRowV2 ToRow(Tmp t)
    {
        IpEntry e = t.E;
        NetTopIpRowV2 r = new NetTopIpRowV2();
        if (e.V6) { r.Ip = new IPAddress(e.Key6.ToByteArray()).ToString(); }
        else
        {
            r.Ip = (e.Key4 & 0xFF) + "." + ((e.Key4 >> 8) & 0xFF) + "." + ((e.Key4 >> 16) & 0xFF) + "." + (e.Key4 >> 24);
        }
        r.TotalSent = t.TS;
        r.TotalRecv = t.TR;
        r.WinSent = t.WS;
        r.WinRecv = t.WR;
        r.Ports = TopPorts(e);
        r.Procs = TopProcs(e);
        return r;
    }

    // Liefert die Top-N-Gegenstellen nach Gesamtvolumen UND nach Zeitfenster (Vereinigungsmenge).
    public static NetTopIpRowV2[] SnapshotIps(int topN)
    {
        long nowB = NowSec() / BucketSec;
        long minB = nowB - Buckets + 1;
        List<NetTopIpRowV2> result = new List<NetTopIpRowV2>();
        lock (Sync)
        {
            List<Tmp> all = new List<Tmp>(Ips4.Count + Ips6.Count);
            foreach (IpEntry e4 in Ips4.Values) { all.Add(MakeTmp(e4, minB)); }
            foreach (IpEntry e6 in Ips6.Values) { all.Add(MakeTmp(e6, minB)); }

            List<Tmp> byTotal = new List<Tmp>(all);
            byTotal.Sort(delegate (Tmp a, Tmp b) { return (b.TS + b.TR).CompareTo(a.TS + a.TR); });
            List<Tmp> byWin = new List<Tmp>(all);
            byWin.Sort(delegate (Tmp a, Tmp b) { return (b.WS + b.WR).CompareTo(a.WS + a.WR); });

            List<Tmp> pick = new List<Tmp>();
            for (int i = 0; i < topN && i < byTotal.Count; i++) { pick.Add(byTotal[i]); }
            for (int i = 0; i < topN && i < byWin.Count; i++)
            {
                if (!pick.Contains(byWin[i])) { pick.Add(byWin[i]); }
            }
            foreach (Tmp t in pick) { result.Add(ToRow(t)); }
        }
        return result.ToArray();
    }
}
'@

if (-not ('NetTopMonitorV2' -as [type])) {
    Add-Type -TypeDefinition $CSharp -Language CSharp
}

# ---------------------------------------------------------------------------
# Hilfsfunktionen
# ---------------------------------------------------------------------------
$PortNamen = @{
    22 = 'SSH'; 53 = 'DNS'; 80 = 'HTTP'; 88 = 'Kerberos'; 123 = 'NTP'; 135 = 'RPC'; 139 = 'NetBIOS'
    389 = 'LDAP'; 443 = 'HTTPS'; 445 = 'SMB'; 636 = 'LDAPS'; 1433 = 'MSSQL'; 1494 = 'ICA'
    2049 = 'NFS'; 2598 = 'ICA-CGP'; 3050 = 'Firebird'; 3260 = 'iSCSI'; 3268 = 'GC'; 3306 = 'MySQL'
    3389 = 'RDP'; 5985 = 'WinRM'; 5986 = 'WinRMS'; 8080 = 'HTTP-Alt'; 8443 = 'HTTPS-Alt'
}
$DnsCache = @{}

function Get-ServiceMap {
    # PID -> Liste laufender Dienste (macht svchost lesbar)
    $map = @{}
    $dienste = Get-CimInstance -ClassName Win32_Service -Filter "State='Running' AND ProcessId<>0"
    foreach ($d in $dienste) {
        $k = [int]$d.ProcessId
        if ($map.ContainsKey($k)) { $map[$k] += $d.Name } else { $map[$k] = @($d.Name) }
    }
    return $map
}

function Update-LocalAddresses {
    # Eigene IP-Adressen an den Consumer melden (aendern sich z. B. beim Hotspot-Wechsel)
    try {
        $adressen = @(Get-NetIPAddress -ErrorAction Stop | ForEach-Object { [string]$_.IPAddress })
        [NetTopMonitorV2]::SetLocalAddresses([string[]]$adressen)
    }
    catch {
        Write-Verbose ('Lokale Adressen konnten nicht gelesen werden: {0}' -f $_.Exception.Message)
    }
}

function Get-AppKey {
    param($Row, $ServiceMap)
    $pidInt = [int]$Row.Pid
    if ($Row.Name -eq 'svchost' -and $ServiceMap.ContainsKey($pidInt)) {
        $namen = @($ServiceMap[$pidInt])
        $text = (($namen | Select-Object -First 3) -join ',')
        if ($namen.Count -gt 3) { $text += ',...' }
        return "svchost [$text]"
    }
    return [string]$Row.Name
}

function Format-Ports {
    param([string]$Ports)
    if ([string]::IsNullOrEmpty($Ports)) { return '-' }
    $teile = foreach ($p in $Ports.Split(',')) {
        $n = [int]$p
        if ($PortNamen.ContainsKey($n)) { '{0} ({1})' -f $n, $PortNamen[$n] } else { [string]$n }
    }
    return ($teile -join ', ')
}

function Get-DnsName {
    param([string]$Ip)
    if ($DnsCache.ContainsKey($Ip)) { return $DnsCache[$Ip] }
    $name = ''
    try {
        $r = @(Resolve-DnsName -Name $Ip -Type PTR -DnsOnly -QuickTimeout -ErrorAction Stop |
            Where-Object { $_.Type -eq 'PTR' } | Select-Object -First 1)
        if ($r.Count -gt 0) { $name = [string]$r[0].NameHost }
    }
    catch {
        $name = ''
    }
    $DnsCache[$Ip] = $name
    return $name
}

function Write-Top {
    param(
        [string]$Titel,
        [object[]]$Items,
        [string]$SendProp,
        [string]$RecvProp,
        [int]$N
    )
    Write-Host $Titel -ForegroundColor Cyan
    Write-Host ('{0,-3} {1,-40} {2,13} {3,13} {4,13}' -f '#', 'Anwendung', 'Gesendet MB', 'Empfangen MB', 'Summe MB')
    $sortiert = @($Items |
        Where-Object { ($_.$SendProp + $_.$RecvProp) -gt 0 } |
        Sort-Object { $_.$SendProp + $_.$RecvProp } -Descending |
        Select-Object -First $N)
    $i = 0
    foreach ($it in $sortiert) {
        $i++
        $name = [string]$it.App
        if ($name.Length -gt 40) { $name = $name.Substring(0, 39) + '~' }
        $s = [double]$it.$SendProp
        $r = [double]$it.$RecvProp
        Write-Host ('{0,-3} {1,-40} {2,13:N1} {3,13:N1} {4,13:N1}' -f $i, $name, ($s / 1MB), ($r / 1MB), (($s + $r) / 1MB))
    }
    if ($i -eq 0) { Write-Host '    (noch keine Daten)' }
    Write-Host ''
}

function Write-TopZiele {
    param(
        [string]$Titel,
        [object[]]$Items,
        [string]$SendProp,
        [string]$RecvProp,
        [int]$N,
        [bool]$Dns
    )
    Write-Host $Titel -ForegroundColor Cyan
    Write-Host ('{0,-3} {1,-40} {2,13} {3,13} {4,13}' -f '#', 'Ziel-IP', 'Gesendet MB', 'Empfangen MB', 'Summe MB')
    $sortiert = @($Items |
        Where-Object { ($_.$SendProp + $_.$RecvProp) -gt 0 } |
        Sort-Object { $_.$SendProp + $_.$RecvProp } -Descending |
        Select-Object -First $N)
    $i = 0
    foreach ($it in $sortiert) {
        $i++
        $ziel = [string]$it.Ip
        if ($Dns) {
            $dn = Get-DnsName -Ip $ziel
            if ($dn) { $ziel = '{0} ({1})' -f $ziel, $dn }
        }
        if ($ziel.Length -gt 40) { $ziel = $ziel.Substring(0, 39) + '~' }
        $s = [double]$it.$SendProp
        $r = [double]$it.$RecvProp
        Write-Host ('{0,-3} {1,-40} {2,13:N1} {3,13:N1} {4,13:N1}' -f $i, $ziel, ($s / 1MB), ($r / 1MB), (($s + $r) / 1MB))
        Write-Host ('    Ports: {0}   Prozesse: {1}' -f (Format-Ports -Ports $it.Ports), $it.Procs) -ForegroundColor DarkGray
    }
    if ($i -eq 0) { Write-Host '    (noch keine Daten)' }
    Write-Host ''
}

# ---------------------------------------------------------------------------
# Hauptschleife
# ---------------------------------------------------------------------------
$startZeit = Get-Date
$letzteAgg = @()
$letzteIps = @()
$ansicht = $Ansicht
$beenden = $false
$tastenOk = $true

$serviceMap = Get-ServiceMap
$hilfsZeit = Get-Date
Update-LocalAddresses

[NetTopMonitorV2]::Start($FensterMinuten, $BucketSekunden, $NurOeffentlich.IsPresent, $SessionName)

try {
    while (-not $beenden) {
        if (((Get-Date) - $hilfsZeit).TotalSeconds -ge 30) {
            $serviceMap = Get-ServiceMap
            Update-LocalAddresses
            $hilfsZeit = Get-Date
        }

        # --- Programme aggregieren ---
        $zeilen = @([NetTopMonitorV2]::Snapshot())
        $agg = @{}
        $sumS = 0.0
        $sumR = 0.0
        foreach ($z in $zeilen) {
            $key = Get-AppKey -Row $z -ServiceMap $serviceMap
            if (-not $agg.ContainsKey($key)) {
                $agg[$key] = [pscustomobject]@{ App = $key; TS = 0L; TR = 0L; WS = 0L; WR = 0L }
            }
            $o = $agg[$key]
            $o.TS += $z.TotalSent
            $o.TR += $z.TotalRecv
            $o.WS += $z.WinSent
            $o.WR += $z.WinRecv
            $sumS += $z.TotalSent
            $sumR += $z.TotalRecv
        }
        $letzteAgg = @($agg.Values)
        $letzteIps = @([NetTopMonitorV2]::SnapshotIps($AnzahlZeilen))

        # --- Anzeige ---
        $lauf = (Get-Date) - $startZeit
        Clear-Host
        Write-Host ('NetTop 1.1 - Laufzeit {0:hh\:mm\:ss} - Start {1:HH:mm:ss} - Strg+C oder Q beendet' -f $lauf, $startZeit)
        $filter = 'alle Nicht-Loopback-Adressen'
        if ($NurOeffentlich.IsPresent) { $filter = 'nur oeffentliche Internet-Adressen' }
        Write-Host ('Filter: {0} - Ereignisse: {1}' -f $filter, [NetTopMonitorV2]::Events)
        Write-Host ('Gesamt seit Start: gesendet {0:N1} MB, empfangen {1:N1} MB' -f ($sumS / 1MB), ($sumR / 1MB))
        Write-Host ('Ansicht: {0}   Tasten: [1] Programme  [2] Ziele  [3] Beides  [Q] Beenden' -f $ansicht) -ForegroundColor DarkGray
        Write-Host ''

        if ($ansicht -eq 'Programme' -or $ansicht -eq 'Beides') {
            Write-Top -Titel 'TOP Programme seit Start des Scripts' -Items $letzteAgg -SendProp 'TS' -RecvProp 'TR' -N $AnzahlZeilen
            Write-Top -Titel ('TOP Programme der letzten {0} Minuten' -f $FensterMinuten) -Items $letzteAgg -SendProp 'WS' -RecvProp 'WR' -N $AnzahlZeilen
        }
        if ($ansicht -eq 'Ziele' -or $ansicht -eq 'Beides') {
            Write-TopZiele -Titel 'TOP Ziel-IPs seit Start des Scripts' -Items $letzteIps -SendProp 'TotalSent' -RecvProp 'TotalRecv' -N $AnzahlZeilen -Dns $DnsAufloesen.IsPresent
            Write-TopZiele -Titel ('TOP Ziel-IPs der letzten {0} Minuten' -f $FensterMinuten) -Items $letzteIps -SendProp 'WinSent' -RecvProp 'WinRecv' -N $AnzahlZeilen -Dns $DnsAufloesen.IsPresent
            if ([NetTopMonitorV2]::IpOverflow -gt 0) {
                Write-Host ('Hinweis: Ziel-Tabelle voll, {0} Ereignisse neuer Adressen wurden verworfen.' -f [NetTopMonitorV2]::IpOverflow) -ForegroundColor Yellow
            }
        }
        if ($lauf.TotalSeconds -gt 30 -and [NetTopMonitorV2]::Events -eq 0) {
            Write-Host 'Hinweis: Bisher keine Ereignisse empfangen. Ist Netzwerkverkehr aktiv und der Filter passend?' -ForegroundColor Yellow
        }

        # --- Warten, dabei Tasten auswerten ---
        $naechste = (Get-Date).AddSeconds($AktualisierungSekunden)
        $neuZeichnen = $false
        while (-not $neuZeichnen -and -not $beenden -and (Get-Date) -lt $naechste) {
            if ($tastenOk) {
                try {
                    while ([Console]::KeyAvailable) {
                        $taste = [string][Console]::ReadKey($true).KeyChar
                        if ($taste -eq '1') { $ansicht = 'Programme'; $neuZeichnen = $true }
                        elseif ($taste -eq '2') { $ansicht = 'Ziele'; $neuZeichnen = $true }
                        elseif ($taste -eq '3') { $ansicht = 'Beides'; $neuZeichnen = $true }
                        elseif ($taste -eq 'q') { $beenden = $true }
                    }
                }
                catch {
                    # Konsole ohne Tastaturzugriff (z. B. umgeleitet): nur Strg+C
                    $tastenOk = $false
                }
            }
            Start-Sleep -Milliseconds 200
        }
    }
}
finally {
    [NetTopMonitorV2]::Stop()
    if ($CsvVoll -and $letzteAgg.Count -gt 0) {
        $letzteAgg |
            Sort-Object { $_.TS + $_.TR } -Descending |
            ForEach-Object {
                [pscustomobject]@{
                    Anwendung        = $_.App
                    GesendetMB       = [math]::Round($_.TS / 1MB, 2)
                    EmpfangenMB      = [math]::Round($_.TR / 1MB, 2)
                    SummeMB          = [math]::Round(($_.TS + $_.TR) / 1MB, 2)
                    FensterGesendet  = [math]::Round($_.WS / 1MB, 2)
                    FensterEmpfangen = [math]::Round($_.WR / 1MB, 2)
                }
            } |
            Export-Csv -LiteralPath $CsvVoll -NoTypeInformation -Encoding UTF8 -NoClobber
        Write-Host ('Ergebnis (Programme) gespeichert: {0}' -f $CsvVoll)
    }
    if ($CsvZieleVoll -and $letzteIps.Count -gt 0) {
        $letzteIps |
            Sort-Object { $_.TotalSent + $_.TotalRecv } -Descending |
            ForEach-Object {
                [pscustomobject]@{
                    ZielIP           = $_.Ip
                    GesendetMB       = [math]::Round($_.TotalSent / 1MB, 2)
                    EmpfangenMB      = [math]::Round($_.TotalRecv / 1MB, 2)
                    SummeMB          = [math]::Round(($_.TotalSent + $_.TotalRecv) / 1MB, 2)
                    FensterGesendet  = [math]::Round($_.WinSent / 1MB, 2)
                    FensterEmpfangen = [math]::Round($_.WinRecv / 1MB, 2)
                    Ports            = $_.Ports
                    Prozesse         = $_.Procs
                }
            } |
            Export-Csv -LiteralPath $CsvZieleVoll -NoTypeInformation -Encoding UTF8 -NoClobber
        Write-Host ('Ergebnis (Ziele) gespeichert: {0}' -f $CsvZieleVoll)
    }
    Write-Host 'NetTop beendet, ETW-Session gestoppt.'
}
