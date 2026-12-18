// Tunnel fixture adapted from DIYgod/Pinky tunnel_test.go (Apache-2.0). See Pinky-LICENSE.
package main

import (
	"bytes"
	"encoding/binary"
	"net"
	"net/netip"
	"testing"
	"time"

	"github.com/danielpaulus/go-ios/ios"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/checksum"
	"gvisor.dev/gvisor/pkg/tcpip/header"
)

var (
	testTunnelHost   = netip.MustParseAddr("fd7b:2e8c:1d3a::2")
	testTunnelDevice = netip.MustParseAddr("fd7b:2e8c:1d3a::1")
)

// newTestTunnel is a tunnel with the real stack and nothing behind it:
// packets from the device go in through deliver, and what the stack sends
// back stays queued on its link.
func newTestTunnel(t *testing.T) *Tunnel {
	t.Helper()
	s, link, nic, err := newStack(testTunnelHost, 1280)
	if err != nil {
		t.Fatal(err)
	}
	tn := &Tunnel{stack: s, link: link, nic: nic, host: testTunnelHost, device: testTunnelDevice, mtu: 1280, done: make(chan struct{})}
	t.Cleanup(func() {
		tn.Close() // a tunnel without a listener leaves its stack open
		link.Close()
		s.Close()
	})
	return tn
}

// udpPacket is an IPv6 packet from src to dst carrying one UDP datagram,
// its checksum right.
func udpPacket(src, dst netip.Addr, srcPort, dstPort uint16, payload []byte) []byte {
	n := header.UDPMinimumSize + len(payload)
	b := make([]byte, header.IPv6MinimumSize+n)
	from, to := tcpip.AddrFrom16(src.As16()), tcpip.AddrFrom16(dst.As16())
	header.IPv6(b).Encode(&header.IPv6Fields{
		PayloadLength: uint16(n), TransportProtocol: header.UDPProtocolNumber, HopLimit: 64, SrcAddr: from, DstAddr: to,
	})
	u := header.UDP(b[header.IPv6MinimumSize:])
	u.Encode(&header.UDPFields{SrcPort: srcPort, DstPort: dstPort, Length: uint16(n)})
	copy(u.Payload(), payload)
	xsum := header.PseudoHeaderChecksum(header.UDPProtocolNumber, from, to, uint16(n))
	u.SetChecksum(^u.CalculateChecksum(checksum.Checksum(payload, xsum)))
	return b
}

func TestInMemoryVideoDatagram(t *testing.T) {
	tn := newTestTunnel(t)
	conn, err := tn.ListenUDP(1 << 20)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	port := uint16(conn.LocalAddr().(*net.UDPAddr).Port)
	payload := rtpPkt(true, 96, 123, 456, []byte{0x65, 0x84})
	tn.deliver(udpPacket(testTunnelDevice, testTunnelHost, 51000, port, payload))
	buf := make([]byte, 128)
	conn.SetReadDeadline(time.Now().Add(time.Second))
	n, _, err := conn.ReadFrom(buf)
	if err != nil || !bytes.Equal(payload, buf[:n]) {
		t.Fatal(n, err)
	}
}

func TestAccessUnitsForSwiftDecoder(t *testing.T) {
	for codec, units := range map[string][][]byte{
		"avc":  {{0x67, 0x64}, {0x68, 0xab}, {0x65, 0x84}},
		"hevc": {hevcNAL(32, 1), hevcNAL(33, 1), hevcNAL(34, 1), hevcNAL(19, 1)},
	} {
		t.Run(codec, func(t *testing.T) {
			var f frames
			var out bytes.Buffer
			seq := uint16(65534)
			for i, nal := range units {
				if err := f.push(rtpPacket{Seq: seq, TS: 10, Marker: i == len(units)-1, Payload: nal}, &out); err != nil {
					t.Fatal(err)
				}
				seq++
			}
			flags := byte(0)
			if codec == "hevc" {
				flags = 2
			}
			check := func(flag byte, want []byte) {
				t.Helper()
				var length uint32
				if err := binary.Read(&out, binary.BigEndian, &length); err != nil {
					t.Fatal(err)
				}
				if length != uint32(1+len(want)) || !bytes.Equal(out.Next(int(length)), append([]byte{flag}, want...)) {
					t.Fatalf("invalid frame with flag %d", flag)
				}
			}
			check(flags|1, annexB(units[:len(units)-1]))
			check(flags, annexB(units[len(units)-1:]))
			if out.Len() != 0 || f.needKey || f.seq < 65536 {
				t.Fatal("invalid sequence wrap")
			}
			// Drop one packet. Do not forward an incomplete picture or its dependent frame.
			for i := 1; i <= 2; i++ {
				err := f.push(rtpPacket{Seq: seq + uint16(i), TS: 10 + uint32(i), Marker: true, Payload: []byte{0x41, 1}}, &out)
				if err != nil || out.Len() != 0 || !f.needKey {
					t.Fatal("damaged frame escaped", err)
				}
			}
			err := f.push(rtpPacket{Seq: seq + 3, TS: 13, Marker: true, Payload: units[len(units)-1]}, &out)
			if err != nil || f.needKey || out.Len() == 0 {
				t.Fatal("no recovery", err)
			}
		})
	}
}

func TestInventoryPreservesTransports(t *testing.T) {
	var entries []ios.DeviceEntry
	for _, v := range []endpoint{{"d", "USB"}, {"d", "Network"}, {"", "Network"}, {"d", "other"}} {
		entries = append(entries, ios.DeviceEntry{Properties: ios.DeviceProperties{SerialNumber: v.ID, ConnectionType: v.Transport}})
	}
	items := inventory(entries)
	if len(items) != 2 || items[0].Transport != "USB" || items[1].Transport != "Network" {
		t.Fatal(items)
	}
}
