// TaurossLocation is a per-window helper. It has no daemon or external CLI dependencies.
package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"os"
	"strings"
	"time"

	"github.com/danielpaulus/go-ios/ios"
)

type point struct {
	Latitude  float64 `json:"latitude"`
	Longitude float64 `json:"longitude"`
}
type request struct {
	Points   []point `json:"points"`
	Speed    float64 `json:"speed"`
	Clear    bool    `json:"clear"`
	Download bool    `json:"download"`
}
type event struct {
	State   string `json:"state"`
	Message string `json:"message"`
}

func send(state, message string) {
	if len(os.Args) > 1 && (os.Args[1] == "mirror" || os.Args[1] == "wifi") {
		return
	}
	_ = json.NewEncoder(os.Stdout).Encode(event{state, message})
}

func (r request) valid() bool {
	if r.Clear {
		return len(r.Points) == 0
	}
	if len(r.Points) == 0 || (len(r.Points) > 1 && !(r.Speed > 0 && r.Speed <= 100)) {
		return false
	}
	for _, p := range r.Points {
		if !(math.Abs(p.Latitude) <= 90 && math.Abs(p.Longitude) <= 180) {
			return false
		}
	}
	return true
}

// Advance by actual elapsed time, including partial segments and date-line crossings.
func (r *request) advance(meters float64) point {
	for len(r.Points) > 1 {
		a, b := r.Points[0], r.Points[1]
		lat, lon := b.Latitude-a.Latitude, math.Remainder(b.Longitude-a.Longitude, 360)
		const rad = math.Pi / 180
		h := math.Pow(math.Sin(lat*rad/2), 2) + math.Cos(a.Latitude*rad)*math.Cos(b.Latitude*rad)*math.Pow(math.Sin(lon*rad/2), 2)
		distance := 12742000 * math.Asin(math.Sqrt(math.Min(1, h)))
		if distance > meters {
			f := meters / distance
			r.Points[0] = point{a.Latitude + f*lat, math.Remainder(a.Longitude+f*lon, 360)}
			break
		}
		meters -= distance
		r.Points = r.Points[1:]
	}
	return r.Points[0]
}

type service interface {
	StartSimulateLocation(float64, float64) error
	StopSimulateLocation() error
}

func simulate(s service, r request, input <-chan request, emit func(string, string)) (err error) {
	// EOF also occurs if Tauross exits unexpectedly. Always try to restore the real GPS.
	defer func() {
		timer := time.AfterFunc(6*time.Second, func() { send("error", "Stop timed out. Reconnect and press Stop."); os.Exit(1) })
		defer timer.Stop()
		if e := s.StopSimulateLocation(); e != nil {
			err = errors.New("Could not restore location. Reconnect and press Stop.")
		}
	}()
	ticker := time.NewTicker(time.Second)
	defer ticker.Stop()
	for !r.Clear {
		p := r.Points[0]
		last := time.Now()
		if err := s.StartSimulateLocation(p.Latitude, p.Longitude); err != nil {
			return errors.New("The device rejected location simulation. Check Developer Mode and the connection.")
		}
		emit("active", fmt.Sprintf("Simulating %.5f, %.5f", p.Latitude, p.Longitude))
		for {
			select {
			case next, ok := <-input:
				if !ok {
					return nil
				}
				r = next
			case now := <-ticker.C:
				if len(r.Points) == 1 || !now.After(last) {
					continue
				}
				p = r.advance(now.Sub(last).Seconds() * r.Speed)
				last = now
				if err := s.StartSimulateLocation(p.Latitude, p.Longitude); err != nil {
					return errors.New("Route interrupted. Check the device connection.")
				}
				if len(r.Points) == 1 {
					emit("active", "Route complete. Holding the last point.")
				}
				continue
			}
			break
		}
	}
	return nil
}

func readInput(reader io.Reader, input chan<- request) {
	defer close(input)
	scanner := bufio.NewScanner(reader)
	scanner.Buffer(make([]byte, 4096), 1024*1024)
	for scanner.Scan() {
		var r request
		if json.Unmarshal(scanner.Bytes(), &r) != nil || !r.valid() {
			send("error", "Invalid location or route.")
			return
		}
		input <- r
		if r.Clear {
			return
		}
	}
}

func main() {
	if len(os.Args) >= 2 && os.Args[1] == "mirror" {
		os.Exit(mirrorCommand(os.Args[2:]))
	}
	if len(os.Args) == 3 && os.Args[1] == "wifi" {
		if err := enableWiFi(os.Args[2]); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		return
	}
	if len(os.Args) == 2 && os.Args[1] == "inventory" {
		devices, err := ios.ListDevices()
		if err != nil {
			os.Exit(1)
		}
		_ = json.NewEncoder(os.Stdout).Encode(inventory(devices.DeviceList))
		return
	}
	if len(os.Args) == 2 && os.Args[1] == "--check" {
		send("ready", "TaurossLocation")
		return
	}
	if len(os.Args) != 4 || os.Args[1] != "run" || strings.TrimSpace(os.Args[2]) == "" {
		os.Exit(2)
	}
	input := make(chan request, 1)
	go readInput(os.Stdin, input)
	first, ok := <-input
	if !ok {
		return
	}
	timer := time.AfterFunc(150*time.Second, func() { send("error", "Device setup timed out. Unlock the device and try again."); os.Exit(1) })
	err := run(os.Args[2], os.Args[3], first, input, timer)
	timer.Stop()
	if errors.Is(err, errDownload) {
		send("download", "Device support is needed.")
		return
	}
	if err != nil {
		send("error", err.Error())
		return
	}
	send("stopped", "Simulation stopped")
}
