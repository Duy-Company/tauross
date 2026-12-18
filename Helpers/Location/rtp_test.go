// Adapted for Tauross from DIYgod/Pinky, internal/driver/ios/rtp_test.go
// be245c046b89e27f1a0a27c48065743d936a3f5d, Apache-2.0. See Pinky-LICENSE.
// Modified for the standalone Tauross helper and its per-device session.
package main

import (
	"bytes"
	"encoding/binary"
	"testing"
)

func rtpPkt(marker bool, pt uint8, seq uint16, ts uint32, payload []byte) []byte {
	b := []byte{0x80, pt, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1}
	if marker {
		b[1] |= 0x80
	}
	binary.BigEndian.PutUint16(b[2:], seq)
	binary.BigEndian.PutUint32(b[4:], ts)
	return append(b, payload...)
}

func TestParseRTP(t *testing.T) {
	// CSRC count 1, extension with one word, two bytes of padding.
	b := []byte{0xB1, 0xE4, 0x12, 0x34, 0, 0, 0x5D, 0xC0, 0xAA, 0xBB, 0xCC, 0xDD}
	b = append(b, 1, 2, 3, 4)                   // CSRC
	b = append(b, 0xBE, 0xDE, 0, 1, 9, 9, 9, 9) // extension header + one word
	b = append(b, 'h', 'i', 0, 2)               // payload + 2 bytes of padding
	p, err := parseRTP(b)
	if err != nil {
		t.Fatal(err)
	}
	if !p.Marker || p.PT != 100 || p.Seq != 0x1234 || p.TS != 24000 || p.SSRC != 0xAABBCCDD {
		t.Fatalf("header: %+v", p)
	}
	if string(p.Payload) != "hi" {
		t.Fatalf("payload %q", p.Payload)
	}
	if _, err := parseRTP(b[:11]); err == nil {
		t.Fatal("short packet accepted")
	}
	if !isRTCP([]byte{0x81, 200, 0, 6}) || isRTCP(b) {
		t.Fatal("RTCP detection")
	}
}

// hevcNAL builds an HEVC NAL unit of the given type with a body.
func hevcNAL(typ byte, body ...byte) []byte { return append([]byte{typ << 1, 1}, body...) }

func TestDepacketizeHEVC(t *testing.T) {
	vps, sps, pps := hevcNAL(hevcVPS, 1, 2), hevcNAL(hevcSPS, 3), hevcNAL(hevcPPS, 4, 5, 6)
	ap := []byte{hevcAP << 1, 1}
	for _, n := range [][]byte{vps, sps, pps} {
		ap = binary.BigEndian.AppendUint16(ap, uint16(len(n)))
		ap = append(ap, n...)
	}
	var d depacketizer
	var out [][]byte
	out = d.push(ap, out)
	if d.codec != "hevc" || len(out) != 3 || !bytes.Equal(out[0], vps) || !bytes.Equal(out[2], pps) {
		t.Fatalf("aggregation packet: codec %q, %x", d.codec, out)
	}

	// An IDR slice (type 19) in three fragments, the last with the
	// display service's trailer.
	idr := hevcNAL(19, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE)
	fu := func(start, end bool, body ...byte) []byte {
		h := byte(19)
		if start {
			h |= 0x80
		}
		if end {
			h |= 0x40
		}
		return append([]byte{hevcFU << 1, 1, h}, body...)
	}
	out = out[:0]
	out = d.push(fu(true, false, 0xAA, 0xBB), out)
	out = d.push(fu(false, false, 0xCC), out)
	if len(out) != 0 {
		t.Fatal("fragment emitted early")
	}
	last := append([]byte{0xDD, 0xEE}, displayTrailer...)
	out = d.push(fu(false, true, last...), out)
	if len(out) != 1 || !bytes.Equal(out[0], idr) {
		t.Fatalf("reassembled %x, want %x", out, idr)
	}
	if _, key := nalInfo("hevc", out[0]); !key {
		t.Fatal("IDR not a keyframe")
	}

	// A lost middle fragment drops the NAL unit.
	out = out[:0]
	out = d.push(fu(true, false, 1), out)
	d.reset()
	out = d.push(fu(false, true, 2), out)
	if len(out) != 0 {
		t.Fatalf("broken fragment emitted %x", out)
	}

	// A single NAL unit passes through; the trailer goes.
	trail := hevcNAL(1, 7, 7)
	out = d.push(append(append([]byte(nil), trail...), displayTrailer...), out[:0])
	if len(out) != 1 || !bytes.Equal(out[0], trail) {
		t.Fatalf("single NAL %x", out)
	}
	if c, k := nalInfo("hevc", trail); c || k {
		t.Fatal("trailing picture classified as config or key")
	}
}

func TestDepacketizeH264(t *testing.T) {
	sps, pps := []byte{0x67, 0x42, 0x00, 0x1f}, []byte{0x68, 0xCE}
	stap := []byte{0x78}
	for _, n := range [][]byte{sps, pps} {
		stap = binary.BigEndian.AppendUint16(stap, uint16(len(n)))
		stap = append(stap, n...)
	}
	var d depacketizer
	out := d.push(stap, nil)
	if d.codec != "h264" || len(out) != 2 || !bytes.Equal(out[0], sps) {
		t.Fatalf("STAP-A: codec %q %x", d.codec, out)
	}
	out = d.push([]byte{0x7C, 0x85, 1, 2}, out[:0]) // FU-A start, IDR
	out = d.push([]byte{0x7C, 0x45, 3}, out)        // FU-A end
	if len(out) != 1 || !bytes.Equal(out[0], []byte{0x65, 1, 2, 3}) {
		t.Fatalf("FU-A %x", out)
	}
	if c, k := nalInfo("h264", out[0]); c || !k {
		t.Fatal("IDR classification")
	}
}

func TestAnnexB(t *testing.T) {
	got := annexB([][]byte{{1, 2}, {3}})
	want := []byte{0, 0, 0, 1, 1, 2, 0, 0, 0, 1, 3}
	if !bytes.Equal(got, want) {
		t.Fatalf("%x", got)
	}
}
