using System;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;

namespace WslOpenCodeConnection;

public sealed class Host
{
    const string Image = @"C:\Program Files\WSL\wslrelay.exe";
    readonly string distroName;
    readonly int Port;
    public string Target { get; }
    public Uri Endpoint { get; }

    public Host(string distroName, int port)
    {
        if (distroName == null || !Regex.IsMatch(distroName, @"\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z"))
            throw new ArgumentException(nameof(distroName));
        if (port < 1 || port > 65535) throw new ArgumentOutOfRangeException(nameof(port));
        this.distroName = distroName;
        Port = port;
        Target = FormattableString.Invariant($"AgentConfig.OpenCode.WSL.{distroName}.{port}");
        Endpoint = new UriBuilder("http", "127.0.0.1", port).Uri;
    }

    // Fixed management query only: no default distro, login, or guest command.
    public static byte[] ListRunning()
    {
        var start = new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "wsl.exe"), "--list --running --quiet") {
            UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true, CreateNoWindow = true };
        try
        {
            using var process = Process.Start(start);
            using var output = new MemoryStream();
            var stdout = process.StandardOutput.BaseStream.CopyToAsync(output);
            var stderr = process.StandardError.BaseStream.CopyToAsync(Stream.Null);
            if (!process.WaitForExit(5000)) { process.Kill(); throw new TimeoutException(); }
            if (process.ExitCode != 0 || !Task.WaitAll(new[] { stdout, stderr }, 1000))
                throw new InvalidOperationException();
            return output.ToArray();
        }
        catch (TimeoutException) { throw; }
        catch { throw new InvalidOperationException("DistroStatusUnavailable"); }
    }

    public void RequireRunning(byte[] list)
    {
        // Redirected wsl.exe output normally uses UTF-16LE, often without a BOM;
        // WSL_UTF8 configurations may emit UTF-8. Compare whole registered names.
        bool wide = Array.IndexOf(list, (byte)0) >= 0 || (list.Length >= 2 && list[0] == 0xff && list[1] == 0xfe);
        Encoding encoding = wide ? new UnicodeEncoding(false, false, true) : new UTF8Encoding(false, true);
        string names;
        try { names = encoding.GetString(list).TrimStart('\uFEFF'); }
        catch (DecoderFallbackException) { throw new InvalidOperationException("DistroStatusUnavailable"); }
        foreach (var name in names.Split('\n'))
            if (String.Equals(name.TrimEnd('\r'), distroName, StringComparison.Ordinal)) return;
        throw new InvalidOperationException("DistroNotRunning");
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct Credential
    {
        public uint Flags, Type;
        public string TargetName, Comment;
        public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
        public uint Size;
        public IntPtr Blob;
        public uint Persist, AttributeCount;
        public IntPtr Attributes;
        public string Alias, UserName;
    }

    [DllImport("advapi32", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
    static extern bool CredReadW(string name, uint type, uint flags, out IntPtr credential);
    [DllImport("advapi32", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
    static extern bool CredWriteW(ref Credential credential, uint flags);
    [DllImport("advapi32")] static extern void CredFree(IntPtr credential);

    // Only this exact current-user generic target. Do not enumerate the vault.
    IntPtr Read()
    {
        if (CredReadW(Target, 1, 0, out var p)) return p;
        if (Marshal.GetLastWin32Error() == 1168) return IntPtr.Zero;
        throw new InvalidOperationException("CredentialUnavailable");
    }

    static void Free(IntPtr p)
    {
        try
        {
            var c = Marshal.PtrToStructure<Credential>(p);
            for (int i = 0; i < c.Size; i++) Marshal.WriteByte(c.Blob, i, 0);
        }
        finally { CredFree(p); }
    }

    public void Enroll(SecureString password)
    {
        if (password.Length < 1 || password.Length > 1280) throw new InvalidOperationException("InvalidPasswordLength");
        using var gate = new Mutex(false, @"Local\" + Target + ".Enroll");
        if (!gate.WaitOne(0)) throw new InvalidOperationException("EnrollmentBusy");
        try
        {
            var prior = Read();
            if (prior != IntPtr.Zero) { Free(prior); throw new InvalidOperationException("AlreadyEnrolled"); }
            var blob = Marshal.SecureStringToGlobalAllocUnicode(password);
            try
            {
                var c = new Credential { Type = 1, TargetName = Target, UserName = "opencode", Persist = 2,
                    Size = (uint)(2 * password.Length), Blob = blob };
                if (!CredWriteW(ref c, 0)) throw new InvalidOperationException("EnrollmentFailed");
            }
            finally { Marshal.ZeroFreeGlobalAllocUnicode(blob); }
        }
        finally { gate.ReleaseMutex(); }
    }

    [DllImport("iphlpapi")] static extern uint GetExtendedTcpTable(IntPtr buffer, ref int size,
        bool sort, int family, int tableClass, uint reserved);

    // MIB_TCPTABLE_OWNER_PID: count, then 6 DWORDs per IPv4 row (network-order ports).
    int Owner(int clientPort)
    {
        int size = 0;
        if (GetExtendedTcpTable(IntPtr.Zero, ref size, false, 2, 5, 0) != 122 || size < 4) return 0;
        var p = Marshal.AllocHGlobal(size);
        try
        {
            if (GetExtendedTcpTable(p, ref size, false, 2, 5, 0) != 0) return 0;
            int count = Marshal.ReadInt32(p);
            if (count < 0 || count > (size - 4) / 24) return 0;
            int found = 0;
            for (int i = 0; i < count; i++)
            {
                var row = IntPtr.Add(p, 4 + i * 24);
                int Field(int n) => Marshal.ReadInt32(row, n * 4);
                int TcpPort(int n) => (ushort)IPAddress.NetworkToHostOrder((short)Field(n));
                if (Field(0) != (clientPort == 0 ? 2 : 5) || Field(1) != 0x0100007f || TcpPort(2) != Port) continue;
                if (clientPort != 0 && (Field(3) != 0x0100007f || TcpPort(4) != clientPort)) continue;
                if (found != 0) return 0;
                found = Field(5);
            }
            return found;
        }
        finally { Marshal.FreeHGlobal(p); }
    }

    static void Verify(int pid)
    {
        if (pid == 0) throw new InvalidOperationException("RelayUnavailable");
        using var process = Process.GetProcessById(pid);
        if (!String.Equals(process.MainModule?.FileName, Image, StringComparison.OrdinalIgnoreCase))
            throw new InvalidOperationException("UnexpectedListener");
    }

    // Do not give HttpClient the stream until the *accepted connection* belongs to the
    // verified listener. A check of a listening PID alone has a port-rebind race.
    async ValueTask<Stream> Connect(SocketsHttpConnectionContext ctx, CancellationToken token, string expectedWitness)
    {
        if (ctx.DnsEndPoint.Host != "127.0.0.1" || ctx.DnsEndPoint.Port != Port) throw new IOException();
        int pid = Owner(0);
        if (expectedWitness == null) Verify(pid);
        else RequireWitness(expectedWitness, ProcessWitness(pid));
        var socket = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp);
        try
        {
            await socket.ConnectAsync(new IPEndPoint(IPAddress.Loopback, Port), token).ConfigureAwait(false);
            int acceptedPid = Owner(((IPEndPoint)socket.LocalEndPoint).Port);
            if (acceptedPid != pid)
            {
                if (expectedWitness != null) throw new InvalidOperationException("RelayWitnessChanged");
                throw new IOException();
            }
            if (expectedWitness == null) Verify(acceptedPid);
            else RequireWitness(expectedWitness, ProcessWitness(acceptedPid)); // before HTTP receives any stream
            return new NetworkStream(socket, ownsSocket: true);
        }
        catch { socket.Dispose(); throw; }
    }

    public void CheckListener() => Verify(Owner(0));

    static string ProcessWitness(int pid)
    {
        if (pid == 0) throw new InvalidOperationException("RelayUnavailable");
        using var relay = Process.GetProcessById(pid);
        if (!String.Equals(relay.MainModule?.FileName, Image, StringComparison.OrdinalIgnoreCase))
            throw new InvalidOperationException("UnexpectedListener");
        return FormattableString.Invariant($"{pid}:{relay.StartTime.ToUniversalTime().Ticks}");
    }

    // Local-only, not an RPC token. Verify both image identity and process lifetime.
    public string ListenerWitness()
    {
        int pid = Owner(0);
        var witness = ProcessWitness(pid);
        if (Owner(0) != pid) throw new InvalidOperationException("UnexpectedListener");
        return witness;
    }

    internal static void RequireWitness(string expected, string observed)
    {
        if (String.IsNullOrEmpty(expected) || !String.Equals(expected, observed, StringComparison.Ordinal))
            throw new InvalidOperationException("RelayWitnessChanged");
    }

    public HttpClient OpenClient() => OpenClientCore(null); // existing dispatch path

    public HttpClient OpenClient(string expectedWitness)
    {
        if (String.IsNullOrEmpty(expectedWitness)) throw new ArgumentException(nameof(expectedWitness));
        return OpenClientCore(expectedWitness);
    }

    HttpClient OpenClientCore(string expectedWitness)
    {
        if (expectedWitness == null) CheckListener();
        else RequireWitness(expectedWitness, ListenerWitness()); // before credential retrieval
        var p = Read();
        if (p == IntPtr.Zero) throw new InvalidOperationException("NotEnrolled");
        char[] chars = null;
        byte[] bytes = null;
        try
        {
            var c = Marshal.PtrToStructure<Credential>(p);
            if (c.Size == 0 || c.Size > 2560 || c.Size % 2 != 0 || c.UserName != "opencode")
                throw new InvalidOperationException("InvalidCredential");
            const string prefix = "opencode:";
            chars = new char[prefix.Length + c.Size / 2];
            prefix.CopyTo(0, chars, 0, prefix.Length);
            Marshal.Copy(c.Blob, chars, prefix.Length, (int)c.Size / 2);
            bytes = Encoding.UTF8.GetBytes(chars);
            var handler = new SocketsHttpHandler { UseProxy = false, UseCookies = false, AllowAutoRedirect = false,
                ConnectCallback = (ctx, token) => Connect(ctx, token, expectedWitness), ActivityHeadersPropagator = null };
            var client = new HttpClient(handler) { BaseAddress = Endpoint,
                MaxResponseContentBufferSize = 1024 * 1024, Timeout = TimeSpan.FromSeconds(15) };
            // The managed HTTP header is immutable. Keep it inside this short-lived process.
            client.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Basic", Convert.ToBase64String(bytes));
            return client;
        }
        finally
        {
            if (bytes != null) Array.Clear(bytes);
            if (chars != null) Array.Clear(chars);
            Free(p);
        }
    }
}
