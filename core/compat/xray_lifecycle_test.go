//go:build with_utls

package compat

import (
	"bytes"
	"context"
	"io"
	"net"
	"testing"
	"time"
)

// A probe and ordinary traffic can share the same XHTTP HTTP/2 connection.
// Cancelling one stream must preserve its neighbours. After the physical
// connection disappears, a new request must reconnect through the same owner.
func TestXrayXHTTPSharedConnectionLifecycle(t *testing.T) {
	port, publicKey := xrayRealityServer(t, "xhttp")
	out := xrayRealityClient(t, port, publicKey, "xhttp", "firefox").(*XrayOutbound)
	destination := xrayEchoServer(t)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	live, err := out.DialContext(ctx, "tcp", destination)
	if err != nil {
		t.Fatal(err)
	}
	defer live.Close()
	roundTrip := func(connection net.Conn, marker string) {
		t.Helper()
		_ = connection.SetDeadline(time.Now().Add(2 * time.Second))
		payload := bytes.Repeat([]byte(marker), 1024)
		if _, err := connection.Write(payload); err != nil {
			t.Fatal(err)
		}
		reply := make([]byte, len(payload))
		if _, err := io.ReadFull(connection, reply); err != nil {
			t.Fatal(err)
		}
		if !bytes.Equal(reply, payload) {
			t.Fatal("XHTTP stream payload changed")
		}
	}
	roundTrip(live, "live-before-probe")
	for range 5 {
		probeCtx, cancelProbe := context.WithCancel(ctx)
		probe, err := out.DialContext(probeCtx, "tcp", destination)
		if err != nil {
			cancelProbe()
			t.Fatal(err)
		}
		roundTrip(probe, "probe")
		cancelProbe()
		_ = probe.Close()
		roundTrip(live, "live-after-cancel")
	}
	out.mu.Lock()
	sockets := make([]*xraySocket, 0, len(out.sockets))
	for socket := range out.sockets {
		sockets = append(sockets, socket)
	}
	out.mu.Unlock()
	if len(sockets) == 0 {
		t.Fatal("XHTTP did not retain a protected physical connection")
	}
	// Model the old path being closed on a Wi-Fi/cellular change.
	for _, socket := range sockets {
		_ = socket.Close()
	}
	_ = live.Close()
	xrayPayloadRoundTrip(t, out, destination)
}

func TestXrayDialCancelAfterReturnPreservesLiveConnections(t *testing.T) {
	port, publicKey := xrayRealityServer(t, "tcp")
	out := xrayRealityClient(t, port, publicKey, "tcp", "firefox").(*XrayOutbound)

	tcpDest := xrayEchoServer(t)
	tcpDialCtx, cancelTCPDial := context.WithCancel(context.Background())
	tcpConn, err := out.DialContext(tcpDialCtx, "tcp", tcpDest)
	if err != nil {
		cancelTCPDial()
		t.Fatal(err)
	}
	cancelTCPDial()
	_ = tcpConn.SetDeadline(time.Now().Add(3 * time.Second))
	if _, err := tcpConn.Write([]byte("survive-cancel")); err != nil {
		t.Fatalf("TCP write failed after dial ctx cancel: %v", err)
	}
	reply := make([]byte, len("survive-cancel"))
	if _, err := io.ReadFull(tcpConn, reply); err != nil || string(reply) != "survive-cancel" {
		t.Fatalf("TCP read failed after dial ctx cancel: %q, %v", reply, err)
	}

	udpDest := xrayUDPEchoServer(t)
	udpDialCtx, cancelUDPDial := context.WithCancel(context.Background())
	udpConn, err := out.ListenPacket(udpDialCtx, udpDest)
	if err != nil {
		cancelUDPDial()
		t.Fatal(err)
	}
	cancelUDPDial()
	_ = udpConn.SetDeadline(time.Now().Add(3 * time.Second))
	udpAddr := net.UDPAddrFromAddrPort(udpDest.AddrPort())
	if _, err := udpConn.WriteTo([]byte("udp-survive"), udpAddr); err != nil {
		t.Fatalf("UDP write failed after dial ctx cancel: %v", err)
	}
	buf := make([]byte, 64)
	n, _, err := udpConn.ReadFrom(buf)
	if err != nil || string(buf[:n]) != "udp-survive" {
		t.Fatalf("UDP read failed after dial ctx cancel: %q, %v", buf[:n], err)
	}

	_ = out.Close()
	_ = tcpConn.SetReadDeadline(time.Now().Add(time.Second))
	if _, err := tcpConn.Read(reply); err == nil {
		t.Fatal("expected TCP connection to close with outbound")
	}
	_ = udpConn.SetReadDeadline(time.Now().Add(time.Second))
	if _, _, err := udpConn.ReadFrom(buf); err == nil {
		t.Fatal("expected UDP connection to close with outbound")
	}
}
