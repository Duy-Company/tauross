package main

import (
	"bytes"
	"errors"
	"testing"

	"github.com/danielpaulus/go-ios/ios"
	"github.com/danielpaulus/go-ios/ios/xpc"
	"github.com/google/uuid"
)

type testChannel struct {
	sent  []map[string]any
	reply map[string]any
}

func (c *testChannel) Send(msg map[string]any, flags ...uint32) error {
	var buf bytes.Buffer
	if err := xpc.EncodeMessage(&buf, xpc.Message{Flags: flags[0], Body: msg}); err != nil {
		return err
	}
	received, err := xpc.DecodeMessage(&buf)
	if err == nil {
		c.sent = append(c.sent, received.Body)
	}
	return err
}
func (c *testChannel) Close() error                                         { return nil }
func (c *testChannel) ReceiveOnServerClientStream() (map[string]any, error) { return c.reply, nil }

func TestDisplayNegotiation(t *testing.T) {
	tun := newTestTunnel(t)
	cfg := map[string]any{"LocalSSRC": int64(11), "RemoteSSRC": uint64(22), "SourcePort": uint64(9100)}
	c := &testChannel{reply: map[string]any{"CoreDevice.output": map[string]any{"connection": map[string]any{"streamConfig": cfg}}}}
	info, err := startDisplay(c, uuid.New(), tun, 8200)
	if err != nil || info != (videoInfo{9100, 22, 11}) {
		t.Fatal(info, err)
	}
	input := c.sent[0]["CoreDevice.input"].(map[string]any)
	if input["receiverIP"] != testTunnelHost.String() || input["senderIP"] != testTunnelDevice.String() || number(input["receiverPort"]) != 8200 || len(input["negotiatorOffer"].([]byte)) == 0 {
		t.Fatal("invalid video request")
	}
	for _, tc := range []struct {
		domain string
		code   uint64
		locked bool
	}{
		{"com.apple.dt.CoreDeviceError", 10003, true}, {"com.apple.dt.RemotePairingError", 1016, true}, {"other", 10003, false}, {"com.apple.dt.CoreDeviceError", 9022, false},
	} {
		c.reply = map[string]any{"CoreDevice.error": map[string]any{"domain": tc.domain, "code": tc.code}}
		if _, err := startDisplay(c, uuid.New(), tun, 8200); err == nil || errors.Is(err, errLocked) != tc.locked {
			t.Fatal(tc, err)
		}
	}
}
func TestHIDFraming(t *testing.T) {
	c := new(testChannel)
	var input bytes.Buffer
	for _, size := range []byte{58, 19, 39} {
		input.WriteByte(size)
		input.Write(bytes.Repeat([]byte{size}, int(size)))
	}
	if err := forwardInput(&input, ios.DeviceEntry{}, c); err != nil {
		t.Fatal(err)
	}
	if len(c.sent) != 3 {
		t.Fatal("missing input reports")
	}
	for i, service := range []uint64{0x101, 0x501, 0x200} {
		send := c.sent[i]["payload"].(map[string]any)["send"].(map[string]any)
		data := send["_0"].([]byte)
		if send["_1"] != service || int(data[0]) != len(data) {
			t.Fatal(send)
		}
	}
}
