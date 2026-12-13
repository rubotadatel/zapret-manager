Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;
public sealed class VpnRoutingFixture : IDisposable {
    readonly TcpListener listener = new TcpListener(IPAddress.Loopback, 0);
    readonly string marker;
    readonly Thread thread;
    public int Port { get { return ((IPEndPoint)listener.LocalEndpoint).Port; } }
    public static int FreePort() {
        var socket = new TcpListener(IPAddress.Loopback, 0);
        socket.Start();
        try { return ((IPEndPoint)socket.LocalEndpoint).Port; } finally { socket.Stop(); }
    }
    public VpnRoutingFixture(string marker) {
        this.marker = marker;
        listener.Start();
        thread = new Thread(Serve) { IsBackground = true };
        thread.Start();
    }
    static string Request(StreamReader reader) {
        var method = reader.ReadLine() ?? "";
        while (!String.IsNullOrEmpty(reader.ReadLine())) {}
        return method;
    }
    void Serve() {
        for (;;) {
            TcpClient client;
            try { client = listener.AcceptTcpClient(); } catch (SocketException) { return; }
            using (client) try {
                client.ReceiveTimeout = 3000;
                var stream = client.GetStream();
                var read = new StreamReader(stream, Encoding.ASCII);
                var writer = new StreamWriter(stream, Encoding.ASCII);
                writer.NewLine = "\r\n";
                if (Request(read).StartsWith("CONNECT ")) {
                    writer.WriteLine("HTTP/1.1 200 Connection established\r\n");
                    writer.Flush();
                    Request(read);
                }
                writer.Write("HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: " + marker.Length + "\r\n\r\n" + marker);
                writer.Flush();
            } catch (IOException) {}
        }
    }
    public void Dispose() { listener.Stop(); thread.Join(4000); }
}
'@
