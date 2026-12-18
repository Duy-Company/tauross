package main

import (
	"context"
	"errors"
	"strings"
	"time"

	"github.com/danielpaulus/go-ios/ios"
	"github.com/danielpaulus/go-ios/ios/amfi"
	"github.com/danielpaulus/go-ios/ios/imagemounter"
	"github.com/danielpaulus/go-ios/ios/instruments"
)

func isUSB(d ios.DeviceEntry) bool {
	return d.Properties.ConnectionType == "USB" && d.Properties.SerialNumber != ""
}
func selectUSB(devices []ios.DeviceEntry, id string) (ios.DeviceEntry, error) {
	for _, d := range devices {
		if isUSB(d) && strings.EqualFold(d.Properties.SerialNumber, id) {
			return d, nil
		}
	}
	return ios.DeviceEntry{}, errors.New("Connect the selected iPhone or iPad with a USB data cable.")
}
func pair(d ios.DeviceEntry) error {
	if _, err := ios.ReadPairRecord(d.Properties.SerialNumber); err == nil {
		return nil
	}
	send("progress", "Unlock the device and tap Trust on the device.")
	for i := 0; i < 20; i++ {
		err := ios.Pair(d)
		if err == nil {
			return nil
		}
		if !strings.Contains(err.Error(), "PairingDialog") {
			break
		}
		time.Sleep(2 * time.Second)
	}
	return errors.New("Unlock the device, choose Trust This Computer and try again.")
}

// Each new tunnel has its own RSD session. Refresh the service list after mounting support.
func handshake(d *ios.DeviceEntry, t *Tunnel, asHost bool) error {
	rsd, err := ios.NewWithAddrPortDevice(d.Address, t.RSDPort(), *d)
	if err != nil {
		return err
	}
	defer rsd.Close()
	var h ios.RsdHandshakeResponse
	if asHost {
		h, err = rsd.HandshakeAsHost()
	} else {
		h, err = rsd.Handshake()
	}
	if err != nil {
		return err
	}
	if !strings.EqualFold(h.Udid, d.Properties.SerialNumber) {
		return errors.New("The connected device changed.")
	}
	d.Rsd = h
	return nil
}

func run(id, transport string, first request, input <-chan request, timer *time.Timer) error {
	d, err := selectedDevice(id, transport)
	if err != nil {
		return err
	}
	if isUSB(d) {
		if err = pair(d); err != nil {
			return err
		}
	}
	v, err := ios.GetProductVersion(d)
	if err != nil {
		return errors.New("Unlock the device and confirm Trust This Computer.")
	}
	if v.Major() < 17 || (v.Major() == 17 && v.Minor() < 4) {
		return errors.New("Built-in location requires iOS or iPadOS 17.4 or newer.")
	}
	enabled, err := imagemounter.IsDevModeEnabled(d)
	if err != nil {
		return errors.New("Could not check Developer Mode. Unlock the device and try again.")
	}
	if !enabled {
		// Only reveal the switch. The owner enables it and handles the restart.
		if c, e := amfi.New(d); e == nil {
			_ = c.RevealDevMode()
			c.Close()
		}
		return errors.New("Enable Developer Mode in Settings → Privacy & Security on the device, then restart it.")
	}
	send("progress", "Connecting to the device…")
	t, err := openTunnel(context.Background(), d, uploadMTU)
	if err != nil {
		return errors.New("Could not open the device tunnel. Unlock and reconnect the device.")
	}
	defer t.Close()
	d = t.Entry(d, nil)
	if err = handshake(&d, t, v.Major() >= 27); err != nil {
		return errors.New("The device did not respond. Reconnect and retry.")
	}
	const serviceName = "com.apple.instruments.dtservicehub"
	if d.Rsd.GetPort(serviceName) == 0 {
		if err = prepareImage(d, first.Download); err != nil {
			return err
		}
		// Services advertised at the first handshake predate the image mount.
		for i := 0; i < 8 && d.Rsd.GetPort(serviceName) == 0; i++ {
			time.Sleep(time.Second)
			_ = handshake(&d, t, false)
		}
	}
	s, err := instruments.NewLocationSimulationService(d)
	if err != nil {
		return errors.New("Location service unavailable. Check Developer Mode and reconnect the device.")
	}
	timer.Stop()
	// The client must never replay a command through Xcode past this point.
	send("connected", "Location service connected.")
	if first.Clear {
		return simulate(s, first, input, send)
	}
	select {
	case next, ok := <-input:
		if !ok {
			s.Close()
			return nil
		}
		first = next
	default:
	}
	return simulate(s, first, input, send)
}
