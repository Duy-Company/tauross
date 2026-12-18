package main

import (
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"time"

	"github.com/danielpaulus/go-ios/ios"
	"github.com/danielpaulus/go-ios/ios/imagemounter"
)

// The mirror renames the payload paths in each manifest. Payload hashes match
// the two original Apple images and firmware in build 27B52.
const mirror = "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/a9ae4c1c47105d195d860badf04c0e2a835b99d8/PersonalizedImages/Xcode_iOS_DDI_"

var hashes = map[string]map[string]string{
	"Cryptex": {
		"BuildManifest.plist":    "537391eb2f37e604fc693f422c1568af97220067853e663391ba3e8258569d6e",
		"Image.dmg":              "500d4139f7963650e6c796d950267ed38909e7d183ad26bba073257529bfe173",
		"Image.dmg.cryptex_info": "0180ee20ce5daa7978fe38f24c742361726789ea6af82c3c1d2afc480734a531",
		"Image.dmg.root_hash":    "5f3281961396be5fe008e11641ffc25c7db24c11d3789ff0c4ff0fa6d47b94ca",
		"Image.dmg.trustcache":   "2719aa3f1c99245432512116fb8a56d55ec224c706e545772d4c17c1233ac475",
	},
	"Personalized": {
		"BuildManifest.plist":  "3c4eee2be4a0a853044dc32dbbd62699302b1dfd317aaf4f1cf36368b7639bb0",
		"Image.dmg":            "0de55b0ccde9d5790c9c9f4e1a413225443fce7ea75acb503aca11e7d8156646",
		"Image.dmg.trustcache": "f0fb56da2829f69b8aae113584349635738e68d77c82a726ed72040890f16bf4",
	},
}
var errDownload = errors.New("Device support download required.")

func verify(reader io.Reader, expected string, output io.Writer) bool {
	h := sha256.New()
	const max = 24 << 20
	n, err := io.Copy(io.MultiWriter(h, output), io.LimitReader(reader, max+1))
	return err == nil && n <= max && fmt.Sprintf("%x", h.Sum(nil)) == expected
}

func ensureFile(path, url, expected string, download bool) error {
	if f, err := os.Open(path); err == nil {
		valid := verify(f, expected, io.Discard)
		f.Close()
		if valid {
			return nil
		}
	}
	if !download {
		return errDownload
	}
	resp, err := (&http.Client{Timeout: 60 * time.Second}).Get(url)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return errors.New(resp.Status)
	}
	tmp, err := os.CreateTemp(filepath.Dir(path), "part-*")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	valid := verify(resp.Body, expected, tmp)
	if err := tmp.Close(); err != nil {
		return err
	}
	if !valid {
		return errors.New("Device support checksum failed.")
	}
	return os.Rename(tmp.Name(), path)
}

func prepareImage(d ios.DeviceEntry, download bool) error {
	m, err := imagemounter.NewImageMounter(d)
	if err != nil {
		return errors.New("Could not access device support. Unlock the device and retry.")
	}
	defer m.Close()
	images, err := m.ListImages()
	if err != nil {
		return errors.New("Unable to check device support. Reconnect the device.")
	}
	if len(images) > 0 {
		return nil
	}
	const local = "/Library/Developer/DeveloperDiskImages/iOS_DDI/Restore"
	if _, err := os.Stat(filepath.Join(local, "BuildManifest.plist")); err == nil {
		send("progress", "Preparing installed device support…")
		if m.MountImage(local) == nil {
			return nil
		}
	}
	kind := "Personalized"
	if imagemounter.SupportsCryptexDDI(d) {
		kind = "Cryptex"
	}
	cache, err := os.UserCacheDir()
	if err != nil {
		return errors.New("Device support cache unavailable.")
	}
	dir := filepath.Join(cache, "com.tauross.mac", "Location", "27B52", kind)
	if os.MkdirAll(dir, 0700) != nil {
		return errors.New("Cannot create the device support cache.")
	}
	if download {
		send("progress", "Downloading and checking device support…")
	}
	for name, digest := range hashes[kind] {
		err := ensureFile(filepath.Join(dir, name), mirror+kind+"/"+name, digest, download)
		if errors.Is(err, errDownload) {
			return err
		}
		if err != nil {
			return errors.New("Could not download or verify device support. Check your connection and retry.")
		}
	}
	send("progress", "Preparing device support with Apple…")
	if err = m.MountImage(dir); err != nil {
		return errors.New("Device support could not be mounted. Check Internet access and iOS compatibility.")
	}
	return nil
}
