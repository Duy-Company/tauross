// RTP/RTCP over a per-device userspace tunnel. Based on DIYgod/Pinky media.go
// (Apache-2.0), adapted to send Annex B access units to Tauross VideoToolbox.
package main

import (
	"encoding/binary"
	"errors"
	"io"
	"net"
	"time"
)

type frames struct {
	dep                     depacketizer
	seq, received, expected uint32
	ts                      uint32
	pending                 [][]byte
	size                    int
	needKey, damaged        bool
	params                  map[byte][]byte
}

func (f *frames) push(p rtpPacket, w io.Writer) error {
	if f.received > 0 {
		step := int16(p.Seq - uint16(f.seq))
		if step <= 0 {
			return nil
		}
		f.seq += uint32(step)
		f.expected += uint32(step)
		if step > 1 {
			f.needKey = true
			f.dep.reset()
			f.pending = nil
			f.size = 0
			f.damaged = true
		} else if f.ts != p.TS && len(f.pending) > 0 {
			if err := f.flush(w); err != nil {
				return err
			}
		}
	} else {
		f.seq = uint32(p.Seq)
		f.expected = 1
		f.needKey = true
		f.params = make(map[byte][]byte)
	}
	f.ts = p.TS
	f.received++
	f.size += len(p.Payload)
	if f.size > 24<<20 {
		return errors.New("Excessive frame size.")
	}
	f.pending = f.dep.push(p.Payload, f.pending)
	if p.Marker {
		return f.flush(w)
	}
	return nil
}
func (f *frames) flush(w io.Writer) error {
	nals := f.pending
	f.pending = nil
	f.size = 0
	if f.damaged {
		f.damaged = false
		return nil
	}
	var video [][]byte
	key := false
	hevc := f.dep.codec == "hevc"
	flags := byte(0)
	if hevc {
		flags = 2
	}
	for _, n := range nals {
		if len(n) == 0 {
			continue
		}
		config, k := nalInfo(f.dep.codec, n)
		if config {
			tag := n[0] & 31
			if hevc {
				tag = byte(hevcType(n))
			}
			f.params[tag] = n
		} else {
			key = key || k
			video = append(video, n)
		}
	}
	if len(video) == 0 || (f.needKey && !key) {
		return nil
	}
	if key {
		tags := []byte{7, 8}
		if hevc {
			tags = []byte{32, 33, 34}
		}
		var params [][]byte
		for _, tag := range tags {
			if len(f.params[tag]) == 0 {
				f.needKey = true
				return nil
			}
			params = append(params, f.params[tag])
		}
		if err := writeFrame(w, flags|1, annexB(params)); err != nil {
			return err
		}
		f.needKey = false
	}
	return writeFrame(w, flags, annexB(video))
}
func writeFrame(w io.Writer, flags byte, b []byte) error {
	h := binary.BigEndian.AppendUint32(nil, uint32(len(b)+1))
	if _, err := w.Write(append(h, flags)); err != nil {
		return err
	}
	_, err := w.Write(b)
	return err
}
func control(header []byte, fields ...uint32) []byte {
	for _, v := range fields {
		header = binary.BigEndian.AppendUint32(header, v)
	}
	return header
}

func receiveFrames(conn net.PacketConn, t *Tunnel, v videoInfo, out io.Writer) error {
	dst := &net.UDPAddr{IP: t.DeviceAddr().AsSlice(), Port: int(v.port)}
	var f frames
	var lastReport, lastKey, lastSR time.Time
	var sr, previousLost, previousExpected uint32
	b := make([]byte, 65535)
	for {
		_ = conn.SetReadDeadline(time.Now().Add(7 * time.Second))
		n, from, err := conn.ReadFrom(b)
		if err != nil {
			return errors.New("The video stream stopped. Check the connection and unlock the device.")
		}
		if !from.(*net.UDPAddr).IP.Equal(dst.IP) {
			continue
		}
		now := time.Now()
		if isRTCP(b[:n]) {
			if b[1] == 203 {
				return errors.New("The device ended screen sharing.")
			}
			if b[1] == 200 && n >= 16 {
				sr = binary.BigEndian.Uint32(b[10:14])
				lastSR = now
			}
		} else {
			p, e := parseRTP(b[:n])
			if e != nil || len(p.Payload) == 0 {
				continue
			}
			if v.deviceSSRC != 0 && p.SSRC != v.deviceSSRC {
				continue
			}
			if err = f.push(p, out); err != nil {
				return err
			}
			if p.Marker {
				_, _ = conn.WriteTo(control([]byte{0x80, 204, 0, 3}, v.hostSSRC, 5, p.TS), dst)
			}
		}
		if now.Sub(lastReport) >= time.Second {
			lost := f.expected - f.received
			var fraction, delay uint32
			if f.expected > previousExpected {
				fraction = min(255, (lost-previousLost)*256/(f.expected-previousExpected))
			}
			previousLost, previousExpected = lost, f.expected
			if !lastSR.IsZero() {
				delay = uint32(now.Sub(lastSR).Seconds() * 65536)
			}
			rr := control([]byte{0x81, 201, 0, 7}, v.hostSSRC, v.deviceSSRC, fraction<<24|min(lost, 0x7fffff), f.seq, 0, sr, delay)
			_, _ = conn.WriteTo(control(rr, 0x81ca0002, v.hostSSRC, 0x01000000), dst)
			lastReport = now
		}
		if f.needKey && now.Sub(lastKey) > 600*time.Millisecond {
			_, _ = conn.WriteTo(control([]byte{0x81, 206, 0, 2}, v.hostSSRC, v.deviceSSRC), dst)
			lastKey = now
		}
	}
}
