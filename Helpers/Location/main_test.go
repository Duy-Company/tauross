package main

import (
	"crypto/sha256"
	"errors"
	"fmt"
	"github.com/danielpaulus/go-ios/ios"
	"math"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestSelectExactWiredDevice(t *testing.T) {
	devices := []ios.DeviceEntry{
		{DeviceID: 1, Properties: ios.DeviceProperties{ConnectionType: "Network", SerialNumber: "second"}},
		{DeviceID: 2, Properties: ios.DeviceProperties{ConnectionType: "USB", SerialNumber: "first"}},
		{DeviceID: 3, Properties: ios.DeviceProperties{ConnectionType: "USB", SerialNumber: "second"}},
	}
	d, err := selectUSB(devices, "SECOND")
	if err != nil || d.DeviceID != 3 {
		t.Fatal("wrong device")
	}
	for _, id := range []string{"", "missing", "second"} {
		if _, err := selectUSB(devices[:2], id); err == nil {
			t.Fatal("wrong fallback", id)
		}
	}
}
func TestRoute(t *testing.T) {
	r := request{Points: []point{{0, 0}, {0, 0}, {0, 0.001}, {0, 0.002}}, Speed: 5}
	if v := r.advance(166.79); math.Abs(v.Longitude-0.0015) > 0.000001 {
		t.Fatal(v)
	}
	if v := r.advance(500); v != (point{0, 0.002}) || len(r.Points) != 1 {
		t.Fatal(v)
	}
	r.Points = []point{{0, 179.999}, {0, -179.999}}
	if v := r.advance(111.195); math.Abs(math.Abs(v.Longitude)-180) > 0.000001 {
		t.Fatal(v)
	}
}
func TestRequestValidation(t *testing.T) {
	for _, r := range []request{{}, {Points: []point{{91, 45}}}, {Points: []point{{0, 0}, {2, 2}}}, {Points: []point{{0, math.NaN()}}}, {Clear: true, Points: []point{{3, 4}}}} {
		if r.valid() {
			t.Fatal(r)
		}
	}
}

type fakeService struct {
	points []point
	stops  int
	fail   bool
}

func (s *fakeService) StartSimulateLocation(lat, lon float64) error {
	if s.fail {
		return errors.New("fail")
	}
	s.points = append(s.points, point{lat, lon})
	return nil
}
func (s *fakeService) StopSimulateLocation() error { s.stops++; return nil }

func TestStopAndEOF(t *testing.T) {
	for _, end := range []string{"", "{\"clear\":true}\n"} {
		c := make(chan request, 3)
		readInput(strings.NewReader("{\"points\":[{\"latitude\":1,\"longitude\":2}]}\n{\"points\":[{\"latitude\":3,\"longitude\":4}]}\n"+end), c)
		s := &fakeService{}
		if err := simulate(s, <-c, c, func(string, string) {}); err != nil || s.stops != 1 || len(s.points) != 2 || s.points[1] != (point{3, 4}) {
			t.Fatal(s, err)
		}
	}
}
func TestStopWithoutRunningAndFailure(t *testing.T) {
	s := &fakeService{}
	if err := simulate(s, request{Clear: true}, nil, func(string, string) {}); err != nil || len(s.points) > 0 || s.stops != 1 {
		t.Fatal(s, err)
	}
	s.fail = true
	if err := simulate(s, request{Points: []point{{1, 2}}}, nil, func(string, string) {}); err == nil || s.stops != 2 {
		t.Fatal(s, err)
	}
}
func TestCacheCannotBypassChecksum(t *testing.T) {
	p := filepath.Join(t.TempDir(), "payload")
	expected := fmt.Sprintf("%x", sha256.Sum256([]byte("valid")))
	for _, data := range []string{"tampered", "valid"} {
		if err := os.WriteFile(p, []byte(data), 0600); err != nil {
			t.Fatal(err)
		}
		err := ensureFile(p, "", expected, false)
		if data == "valid" && err != nil || data != "valid" && !errors.Is(err, errDownload) {
			t.Fatal(err)
		}
	}
}

func TestDeviceSupportFixture(t *testing.T) {
	root := os.Getenv("TAUROSS_DDI_FIXTURE")
	if root == "" {
		t.Skip("optional offline DDI verification")
	}
	for kind, files := range hashes {
		for name, digest := range files {
			if err := ensureFile(filepath.Join(root, kind, name), "", digest, false); err != nil {
				t.Fatal(kind, name, err)
			}
		}
	}
}
