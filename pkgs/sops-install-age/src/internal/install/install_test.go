package install

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/sha512"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"filippo.io/age"
	"filippo.io/age/armor"

	"sops-install-age/internal/sops"
)

func makeBinaryFixture(t *testing.T, id *age.X25519Identity, plain []byte) []byte {
	t.Helper()
	dataKey := bytes.Repeat([]byte{0x11}, 32)
	lastMod := "2026-12-01T00:00:00Z"
	sum := sha512.Sum512(plain)
	macHex := strings.ToUpper(hex.EncodeToString(sum[:]))

	encVal := func(p []byte, aad string) string {
		block, err := aes.NewCipher(dataKey)
		if err != nil {
			t.Fatal(err)
		}
		iv := bytes.Repeat([]byte{0x42}, 32)
		gcm, err := cipher.NewGCMWithNonceSize(block, len(iv))
		if err != nil {
			t.Fatal(err)
		}
		sealed := gcm.Seal(nil, iv, p, []byte(aad))
		tagStart := len(sealed) - gcm.Overhead()
		return fmt.Sprintf(
			"ENC[AES256_GCM,data:%s,iv:%s,tag:%s,type:str]",
			base64.StdEncoding.EncodeToString(sealed[:tagStart]),
			base64.StdEncoding.EncodeToString(iv),
			base64.StdEncoding.EncodeToString(sealed[tagStart:]),
		)
	}

	var buf bytes.Buffer
	aw := armor.NewWriter(&buf)
	w, err := age.Encrypt(aw, id.Recipient())
	if err != nil {
		t.Fatal(err)
	}
	_, _ = w.Write(dataKey)
	_ = w.Close()
	_ = aw.Close()

	out, err := json.Marshal(sops.BinaryFile{
		Data: encVal(plain, "data:"),
		Sops: sops.Metadata{
			Age: []sops.AgeEntry{{
				Recipient: id.Recipient().String(),
				Enc:       buf.String(),
			}},
			LastModified: lastMod,
			MAC:          encVal([]byte(macHex), lastMod),
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	return out
}

func TestApplyGenerationsAndDiff(t *testing.T) {
	id, err := age.GenerateX25519Identity()
	if err != nil {
		t.Fatal(err)
	}
	td := t.TempDir()
	f1 := filepath.Join(td, "s1.bin")
	f2 := filepath.Join(td, "s2.bin")
	f1New := filepath.Join(td, "s1-new.bin")
	if err := os.WriteFile(f1, makeBinaryFixture(t, id, []byte("v1")), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(f2, makeBinaryFixture(t, id, []byte("keep")), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(f1New, makeBinaryFixture(t, id, []byte("v2")), 0o600); err != nil {
		t.Fatal(err)
	}

	mount := filepath.Join(td, "secrets.d")
	link := filepath.Join(td, "secrets")

	res1, err := Apply(Manifest{
		SecretsMountPoint: mount,
		SymlinkPath:       link,
		Secrets: []SecretSpec{
			{
				Name:         "a/s1",
				Path:         filepath.Join(link, "a/s1"),
				SopsFile:     f1,
				Format:       "binary",
				Mode:         "0400",
				RestartUnits: []string{"sing-box.service"},
			},
			{
				Name:        "b/s2",
				Path:        filepath.Join(link, "b/s2"),
				SopsFile:    f2,
				Format:      "binary",
				Mode:        "0400",
				ReloadUnits: []string{"sshd.service"},
			},
		},
	}, []age.Identity{id}, false)
	if err != nil {
		t.Fatal(err)
	}
	if res1.Generation != 1 || len(res1.RestartUnits) != 0 || len(res1.ReloadUnits) != 0 {
		t.Fatalf("unexpected res1: %+v", res1)
	}

	res2, err := Apply(Manifest{
		SecretsMountPoint: mount,
		SymlinkPath:       link,
		Secrets: []SecretSpec{
			{
				Name:         "a/s1",
				Path:         filepath.Join(link, "a/s1"),
				SopsFile:     f1New,
				Format:       "binary",
				Mode:         "0400",
				RestartUnits: []string{"sing-box.service"},
			},
		},
	}, []age.Identity{id}, false)
	if err != nil {
		t.Fatal(err)
	}
	if res2.Generation != 2 || !reflect.DeepEqual(res2.RestartUnits, []string{"sing-box"}) {
		t.Fatalf("unexpected res2: %+v", res2)
	}
	if got, _ := os.ReadFile(filepath.Join(link, "a/s1")); string(got) != "v2" {
		t.Fatalf("unexpected s1 after update: %q", got)
	}
	if _, err := os.Stat(filepath.Join(link, "b/s2")); !os.IsNotExist(err) {
		t.Fatalf("expected dropped secret b/s2 to be gone")
	}
	if _, err := os.Stat(filepath.Join(mount, "1")); !os.IsNotExist(err) {
		t.Fatalf("expected old generation 1 to be cleaned up")
	}
}
