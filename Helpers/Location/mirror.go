// Display offer, RTCP pacing and HID wire formats adapted for Tauross from
// DIYgod/Pinky (Apache-2.0), go-ios (MIT) and the existing TaurossIOSBridge.
package main

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"strings"
	"time"

	"github.com/danielpaulus/go-ios/ios"
	"github.com/danielpaulus/go-ios/ios/coredevice"
	"github.com/danielpaulus/go-ios/ios/imagemounter"
	"github.com/danielpaulus/go-ios/ios/xpc"
	"github.com/google/uuid"
)

const displayService = "com.apple.coredevice.displayservice"
const inputService = "com.apple.coredevice.hid.universalhidservice"

var errLegacy = errors.New("Control requires iOS 27 or later. Use USB view only or open Location.")
var errLocked = errors.New("Unlock the device to continue.")

type endpoint struct {
	ID        string `json:"id"`
	Transport string `json:"transport"`
}

func inventory(list []ios.DeviceEntry) []endpoint {
	out := []endpoint{}
	for _, d := range list {
		p := d.Properties
		if p.SerialNumber != "" && (p.ConnectionType == "USB" || p.ConnectionType == "Network") {
			out = append(out, endpoint{p.SerialNumber, p.ConnectionType})
		}
	}
	return out
}
func selectedDevice(id, transport string) (ios.DeviceEntry, error) {
	list, err := ios.ListDevices()
	if err != nil {
		return ios.DeviceEntry{}, errors.New("Cannot read the list of connected devices.")
	}
	if transport == "USB" {
		return selectUSB(list.DeviceList, id)
	}
	if transport == "Network" && id != "" {
		for _, d := range list.DeviceList {
			if d.Properties.SerialNumber == id && d.Properties.ConnectionType == "Network" {
				if _, err := ios.ReadPairRecord(id); err != nil {
					return ios.DeviceEntry{}, errors.New("Trust this Mac over USB first.")
				}
				return d, nil
			}
		}
	}
	return ios.DeviceEntry{}, errors.New("The selected device is no longer available over Wi-Fi.")
}

// Called only from the explicit Enable Wi-Fi button, on the selected cable.
func enableWiFi(id string) error {
	d, err := selectedDevice(id, "USB")
	if err != nil {
		return err
	}
	if err = pair(d); err != nil {
		return err
	}
	c, err := ios.ConnectLockdownWithSession(d)
	if err != nil {
		return errLocked
	}
	defer c.Close()
	const key, domain = "EnableWifiConnections", "com.apple.mobile.wireless_lockdown"
	enabled, err := c.GetValueForDomain(key, domain)
	if err != nil {
		return errors.New("Cannot read Wi-Fi settings. Unlock the phone.")
	}
	if enabled != true {
		if err = c.SetValueForDomain(key, domain, true); err != nil {
			return errors.New("Wi-Fi setup failed. Try Show this iPhone when on Wi-Fi in Finder.")
		}
		if enabled, err = c.GetValueForDomain(key, domain); err != nil || enabled != true {
			return errors.New("Wi-Fi setup could not be verified.")
		}
	}
	return nil
}

func mirrorCommand(args []string) int {
	if len(args) != 3 || args[0] == "" {
		return 2
	}
	setup := time.AfterFunc(150*time.Second, func() { fmt.Fprintln(os.Stderr, "Setup timed out. Check the connection."); os.Exit(1) })
	defer setup.Stop()
	d, err := selectedDevice(args[0], args[1])
	if err == nil {
		err = stream(d, args[2] == "download", setup)
	}
	if errors.Is(err, errLocked) {
		return 10
	}
	if errors.Is(err, errLegacy) {
		fmt.Fprintln(os.Stderr, err)
		return 12
	}
	if errors.Is(err, errDownload) {
		return 11
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	return 0
}

func connectionError(err error, message string) error {
	if strings.Contains(err.Error(), "PasswordProtected") || strings.Contains(err.Error(), "DeviceLocked") {
		return errLocked
	}
	return errors.New(message)
}

func stream(d ios.DeviceEntry, download bool, setup *time.Timer) error {
	if isUSB(d) {
		if err := pair(d); err != nil {
			return err
		}
	}
	version, err := ios.GetProductVersion(d)
	if err != nil {
		return connectionError(err, "Unlock and trust this Mac over USB, then retry.")
	}
	if version.Major() < 27 {
		return errLegacy
	}
	if ok, e := imagemounter.IsDevModeEnabled(d); e != nil {
		return connectionError(e, "Cannot check Developer Mode. Unlock the device and reconnect.")
	} else if !ok {
		return errors.New("Enable Developer Mode in Settings → Privacy & Security.")
	}
	t, err := openTunnel(context.Background(), d, uploadMTU)
	if err != nil {
		return connectionError(err, "Cannot open the built-in tunnel. Check Wi-Fi, unlock the device and retry.")
	}
	defer t.Close()
	device := t.Entry(d, nil)
	if err = handshake(&device, t, true); err != nil {
		return errors.New("Device service discovery failed. Unlock and reconnect.")
	}
	if device.Rsd.GetPort(displayService) == 0 || device.Rsd.GetPort(inputService) == 0 {
		if err := prepareImage(device, download); err != nil {
			return err
		}
		for i := 0; i < 8; i++ {
			time.Sleep(time.Second)
			if handshake(&device, t, false) == nil && device.Rsd.GetPort(displayService) > 0 && device.Rsd.GetPort(inputService) > 0 {
				break
			}
		}
	}
	udp, err := t.ListenUDP(8 << 20)
	if err != nil {
		return err
	}
	defer udp.Close()
	media, err := ios.ConnectToXpcServiceTunnelIface(device, displayService)
	if err != nil {
		return errors.New("Display service unavailable. Check iOS 27 and device support.")
	}
	defer media.Close()
	id := uuid.New()
	info, err := startDisplay(media, id, t, udp.LocalAddr().(*net.UDPAddr).Port)
	defer func() {
		timer := time.AfterFunc(2*time.Second, func() { media.Close() })
		defer timer.Stop()
		_ = media.Send(coredevice.BuildRequestWithAction(uuid.New().String(), "com.apple.coredevice.feature.stopmediastream", "com.apple.coredevice.action.mediastreamstop", map[string]any{"avcMediaStreamOptionClientSessionID": map[string]any{"uuid": id}, "stopAll": true}), xpc.HeartbeatRequestFlag)
		_, _ = media.ReceiveOnServerClientStream()
	}()
	if err != nil {
		return err
	}
	hid, err := ios.ConnectToXpcServiceTunnelIface(device, inputService)
	if err != nil {
		return errors.New("Touch control unavailable. Check device support.")
	}
	defer hid.Close()
	setup.Stop()
	ended := make(chan error, 2)
	go func() { ended <- forwardInput(os.Stdin, device, hid) }()
	go func() { ended <- receiveFrames(udp, t, info, os.Stdout) }()
	select {
	case <-t.Done():
		return errors.New("The connection to the device was lost.")
	case err := <-ended:
		return err
	}
}

type videoInfo struct{ port, hostSSRC, deviceSSRC uint32 }

func number(v any) uint32 {
	switch n := v.(type) {
	case int64:
		return uint32(n)
	case uint64:
		return uint32(n)
	case int32:
		return uint32(n)
	case uint32:
		return n
	case int:
		return uint32(n)
	}
	return 0
}

type deviceChannel interface {
	Send(map[string]any, ...uint32) error
	ReceiveOnServerClientStream() (map[string]any, error)
	Close() error
}

func startDisplay(c deviceChannel, id uuid.UUID, t *Tunnel, port int) (videoInfo, error) {
	opts := defaultOfferOptions()
	opts.AllowRTCPFB = true
	offer, err := buildOffer(uuid.New(), binary.BigEndian.Uint32(id[:4]), opts)
	if err != nil {
		return videoInfo{}, err
	}
	input := map[string]any{
		"clientSupportedFeatures": uint64(140), "direction": "output", "negotiatorOffer": offer,
		"options": map[string]any{
			"AVCMediaStreamNegotiatorAccessNetworkType":     map[string]any{"int": int64(1)},
			"AVCMediaStreamNegotiatorTransportProtocolType": map[string]any{"int": int64(2)},
			"CoreDeviceVideoDisplayMode":                    map[string]any{"string": "DisplayByID"},
			"VideoStreamForDisplayID":                       map[string]any{"int": int64(1)},
			"avcMediaStreamOptionClientSessionID":           map[string]any{"uuid": id}},
		"receiverIP": t.HostAddr().String(), "receiverPort": uint64(port), "senderIP": t.DeviceAddr().String(), "timeout": uint64(10), "type": "video",
	}
	timer := time.AfterFunc(14*time.Second, func() { c.Close() })
	defer timer.Stop()
	if err = c.Send(coredevice.BuildRequestWithAction(uuid.New().String(), "com.apple.coredevice.feature.startmediastream", "com.apple.coredevice.action.mediastreamstart", input), xpc.HeartbeatRequestFlag); err != nil {
		return videoInfo{}, err
	}
	res, err := c.ReceiveOnServerClientStream()
	if err != nil {
		return videoInfo{}, errors.New("Display negotiation failed. Unlock the device and close other mirrors.")
	}
	failure, _ := res["CoreDevice.error"].(map[string]any)
	code, domain := number(failure["code"]), failure["domain"]
	if (code == 10003 && (domain == nil || domain == "com.apple.dt.CoreDeviceError")) ||
		(code == 1016 && domain == "com.apple.dt.RemotePairingError") {
		return videoInfo{}, errLocked
	}
	if code == 9022 {
		return videoInfo{}, errors.New("Close apps using the device camera or microphone and retry.")
	}
	out, _ := res["CoreDevice.output"].(map[string]any)
	conn, _ := out["connection"].(map[string]any)
	cfg, _ := conn["streamConfig"].(map[string]any)
	v := videoInfo{number(cfg["SourcePort"]), number(cfg["RemoteSSRC"]), number(cfg["LocalSSRC"])}
	if v.port == 0 || v.port > 65535 {
		return v, errors.New("The device refused screen sharing. Unlock the device and retry.")
	}
	return v, nil
}

func forwardInput(reader io.Reader, d ios.DeviceEntry, hid deviceChannel) error {
	var home *xpc.Connection
	defer func() {
		if home != nil {
			home.Close()
		}
	}()
	for {
		var header [1]byte
		if _, err := io.ReadFull(reader, header[:]); err != nil {
			return nil
		}
		size := header[0]
		service := map[byte]uint64{58: 0x101, 19: 0x501, 39: 0x200}[size]
		if service == 0 && size != 1 {
			return errors.New("Invalid input report.")
		}
		buf := make([]byte, size)
		if _, err := io.ReadFull(reader, buf); err != nil {
			return err
		}
		target := hid
		feature, kind := "com.apple.coredevice.feature.remote.universalhidservice", "Request"
		payload := map[string]any{"send": map[string]any{"_0": buf, "_1": service}}
		if size == 1 {
			if home == nil {
				var err error
				home, err = ios.ConnectToXpcServiceTunnelIface(d, "com.apple.coredevice.hid.indigo")
				if err != nil {
					return errors.New("Home button service unavailable.")
				}
			}
			target = home
			feature, kind = "com.apple.coredevice.feature.remote.hid.button", "IndigoButtonEvent"
			payload = map[string]any{"state": uint64(buf[0]), "usagePage": uint64(12), "usageCode": uint64(64)}
		}
		if err := target.Send(map[string]any{"featureIdentifier": feature, "messageType": kind, "payload": payload}, xpc.HeartbeatRequestFlag); err != nil {
			return errors.New("Device input disconnected.")
		}
	}
}
