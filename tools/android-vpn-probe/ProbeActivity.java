package io.flvpcore.vpnprobe;

import android.app.Activity;
import android.os.Bundle;
import android.net.ConnectivityManager;
import android.net.NetworkCapabilities;
import org.json.JSONObject;
import java.io.*;
import java.net.*;
import java.nio.charset.StandardCharsets;

/** Separate UID: no proxy settings, Network.bindSocket or VPN exemptions. */
public class ProbeActivity extends Activity {
    interface Check { Object run() throws Exception; }
    static void check(JSONObject result, String key, Check action) {
        try { result.put(key, action.run()); }
        catch (Exception e) { try { result.put(key, "ERROR:" + e.toString()); } catch (Exception ignored) {} }
    }
    static String http(String host, int port) throws Exception {
        try (Socket socket = new Socket()) {
            socket.connect(new InetSocketAddress(host, port), 4000);
            socket.setSoTimeout(4000);
            socket.getOutputStream().write(("GET /vpn-proof HTTP/1.1\r\nHost: " + host + "\r\nConnection: close\r\n\r\n").getBytes(StandardCharsets.US_ASCII));
            ByteArrayOutputStream output = new ByteArrayOutputStream();
            byte[] buffer = new byte[4096]; int n;
            while ((n = socket.getInputStream().read(buffer)) != -1) {
                output.write(buffer, 0, n);
                String received = output.toString("UTF-8");
                int headers = received.indexOf("\r\n\r\n");
                if (headers >= 0) {
                    java.util.regex.Matcher length = java.util.regex.Pattern.compile("(?i)Content-Length: (\\d+)").matcher(received.substring(0, headers));
                    if (length.find() && output.size() >= headers + 4 + Integer.parseInt(length.group(1))) break;
                }
            }
            return output.toString("UTF-8");
        }
    }
    static byte[] query() throws Exception {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        out.write(new byte[]{0x12,0x34,1,0,0,1,0,0,0,0,0,0});
        for (String label : "vpn-proof.invalid".split("\\.")) {
            out.write(label.length()); out.write(label.getBytes("US-ASCII"));
        }
        out.write(new byte[]{0,0,1,0,1}); return out.toByteArray();
    }
    static String dns(boolean tcp) throws Exception {
        byte[] response;
        if (tcp) {
            try (Socket s = new Socket()) {
                s.connect(new InetSocketAddress("172.19.0.2", 53), 4000); s.setSoTimeout(4000);
                DataOutputStream out = new DataOutputStream(s.getOutputStream());
                byte[] q = query(); out.writeShort(q.length); out.write(q);
                DataInputStream in = new DataInputStream(s.getInputStream());
                response = new byte[in.readUnsignedShort()]; in.readFully(response);
            }
        } else {
            try (DatagramSocket s = new DatagramSocket()) {
                s.setSoTimeout(4000); byte[] q = query();
                s.send(new DatagramPacket(q, q.length, InetAddress.getByName("172.19.0.2"), 53));
                DatagramPacket packet = new DatagramPacket(new byte[4096], 4096); s.receive(packet);
                response = java.util.Arrays.copyOf(packet.getData(), packet.getLength());
            }
        }
        if (response.length < 16 || response[0] != 0x12 || response[1] != 0x34 || response[7] == 0)
            throw new IOException("Invalid DNS answer");
        return InetAddress.getByAddress(java.util.Arrays.copyOfRange(response, response.length - 4, response.length)).getHostAddress();
    }
    static String udp() throws Exception {
        try (DatagramSocket socket = new DatagramSocket()) {
            return udp(socket);
        }
    }
    static String udp(DatagramSocket socket) throws Exception {
            socket.setSoTimeout(4000);
            byte[] body = "FLOWAY_UDP_REQUEST".getBytes("US-ASCII");
            socket.send(new DatagramPacket(body, body.length, InetAddress.getByName("10.0.2.2"), 18083));
            DatagramPacket packet = new DatagramPacket(new byte[1500], 1500); socket.receive(packet);
            return new String(packet.getData(), 0, packet.getLength(), "US-ASCII");
    }
    static Socket heldTcp() throws Exception {
        Socket socket = new Socket();
        socket.connect(new InetSocketAddress("10.0.2.2", 18089), 4000);
        socket.setSoTimeout(4000);
        return socket;
    }
    static String tcpLine(Socket socket) throws Exception {
        socket.getOutputStream().write("ping\n".getBytes(StandardCharsets.US_ASCII));
        return new BufferedReader(new InputStreamReader(socket.getInputStream(), StandardCharsets.US_ASCII)).readLine();
    }
    void awaitRelease() throws Exception {
        File release = new File(getFilesDir(), "release.txt");
        long deadline = System.currentTimeMillis() + 45000;
        while (!release.exists() && System.currentTimeMillis() < deadline) Thread.sleep(50);
        if (!release.exists()) throw new IOException("Release timed out");
    }
    void writeResult(JSONObject result) throws Exception {
        try (FileOutputStream out = openFileOutput("result.json", MODE_PRIVATE)) {
            out.write(result.toString().getBytes(StandardCharsets.UTF_8));
        }
    }
    @Override public void onCreate(Bundle saved) {
        super.onCreate(saved);
        final String id = getIntent().getStringExtra("id");
        final boolean connected = getIntent().getBooleanExtra("connected", true);
        final boolean quick = getIntent().getBooleanExtra("quick", false);
        final String target = getIntent().getStringExtra("host");
        final boolean holdUdp = getIntent().getBooleanExtra("holdUdp", false);
        final boolean holdTcp = getIntent().getBooleanExtra("holdTcp", false);
        new Thread(() -> {
            JSONObject result = new JSONObject();
            check(result, "id", () -> id);
            if (holdTcp) {
                try (Socket socket = heldTcp()) {
                    result.put("tcpBefore", tcpLine(socket));
                    result.put("phase", "ready"); writeResult(result);
                    awaitRelease();
                    // A TCP connection cannot move between remote servers;
                    // the old stream must close, then a fresh one uses C.
                    boolean closed;
                    try { closed = tcpLine(socket) == null; }
                    catch (SocketTimeoutException e) { throw e; }
                    catch (SocketException e) { closed = true; }
                    result.put("tcpClosed", closed);
                    try (Socket fresh = heldTcp()) { result.put("tcpAfter", tcpLine(fresh)); }
                    result.put("phase", "done"); writeResult(result);
                } catch (Exception e) {
                    try { result.put("error", e.toString()); writeResult(result); } catch (Exception ignored) {}
                }
                runOnUiThread(this::finish); return;
            }
            if (holdUdp) {
                try (DatagramSocket socket = new DatagramSocket()) {
                    result.put("udpBefore", udp(socket));
                    result.put("localPort", socket.getLocalPort());
                    result.put("phase", "ready"); writeResult(result);
                    awaitRelease();
                    // First datagram after a cancelled stack session may be
                    // dropped; retransmit on the same external socket.
                    String reply = null;
                    for (int i = 0; i < 3 && reply == null; i++) {
                        try { reply = udp(socket); } catch (SocketTimeoutException ignored) {}
                    }
                    result.put("udpAfter", reply == null ? "TIMEOUT" : reply);
                    result.put("phase", "done"); writeResult(result);
                } catch (Exception e) {
                    try { result.put("error", e.toString()); writeResult(result); } catch (Exception ignored) {}
                }
                runOnUiThread(this::finish); return;
            }
            check(result, "vpn", () -> {
                ConnectivityManager cm = getSystemService(ConnectivityManager.class);
                NetworkCapabilities caps = cm.getNetworkCapabilities(cm.getActiveNetwork());
                return caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN);
            });
            if (connected) {
                if (!quick) {
                    check(result, "dnsUdp", () -> dns(false));
                    check(result, "dnsTcp", () -> dns(true));
                    check(result, "systemDns", () -> InetAddress.getByName("vpn-proof.invalid").getHostAddress());
                }
                check(result, "tcp", () -> http(target == null ? "vpn-proof.invalid" : target, 18081));
                if (!quick) check(result, "blocked", () -> http("blocked-proof.invalid", 18081));
            } else check(result, "tcp", () -> http("10.0.2.2", 18081));
            check(result, "udp", () -> udp());
            try { writeResult(result); } catch (Exception ignored) {}
            runOnUiThread(this::finish);
        }, "vpn-acceptance").start();
    }
}
