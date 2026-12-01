package sops

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/sha512"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"strings"
	"testing"

	"filippo.io/age"
	"filippo.io/age/armor"
)

func MakeBinaryFixture(t *testing.T, id *age.X25519Identity, plain []byte) []byte {
	t.Helper()
	dataKey := bytes.Repeat([]byte{0x11}, 32)
	lastMod := "2026-12-01T00:00:00Z"
	sum := sha512.Sum512(plain)
	macHex := strings.ToUpper(hex.EncodeToString(sum[:]))

	f := BinaryFile{
		Data: makeENC(t, dataKey, plain, "data:", "str"),
		Sops: Metadata{
			Age: []AgeEntry{{
				Recipient: id.Recipient().String(),
				Enc:       encryptDataKey(t, id, dataKey),
			}},
			LastModified: lastMod,
			MAC:          makeENC(t, dataKey, []byte(macHex), lastMod, "str"),
		},
	}
	out, err := json.Marshal(f)
	if err != nil {
		t.Fatal(err)
	}
	return out
}

func makeENC(t *testing.T, dataKey, plain []byte, aad, typ string) string {
	t.Helper()
	block, err := aes.NewCipher(dataKey)
	if err != nil {
		t.Fatal(err)
	}
	iv := bytes.Repeat([]byte{0x42}, 32)
	gcm, err := cipher.NewGCMWithNonceSize(block, len(iv))
	if err != nil {
		t.Fatal(err)
	}
	sealed := gcm.Seal(nil, iv, plain, []byte(aad))
	tagStart := len(sealed) - gcm.Overhead()
	return fmt.Sprintf(
		"ENC[AES256_GCM,data:%s,iv:%s,tag:%s,type:%s]",
		base64.StdEncoding.EncodeToString(sealed[:tagStart]),
		base64.StdEncoding.EncodeToString(iv),
		base64.StdEncoding.EncodeToString(sealed[tagStart:]),
		typ,
	)
}

func encryptDataKey(t *testing.T, id *age.X25519Identity, dataKey []byte) string {
	t.Helper()
	var buf bytes.Buffer
	aw := armor.NewWriter(&buf)
	w, err := age.Encrypt(aw, id.Recipient())
	if err != nil {
		t.Fatal(err)
	}
	if _, err := w.Write(dataKey); err != nil {
		t.Fatal(err)
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	if err := aw.Close(); err != nil {
		t.Fatal(err)
	}
	return buf.String()
}

func TestBinaryDecryptAndTamperDetection(t *testing.T) {
	id, err := age.GenerateX25519Identity()
	if err != nil {
		t.Fatal(err)
	}
	want := []byte{0x00, 'h', 'e', 'l', 'l', 'o', 0xff, '\n'}
	raw := MakeBinaryFixture(t, id, want)

	doc, err := DecryptBinary(raw, []age.Identity{id})
	if err != nil {
		t.Fatalf("DecryptBinary failed: %v", err)
	}
	got, err := doc.Extract("")
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, want) {
		t.Fatalf("plaintext mismatch: got %x, want %x", got, want)
	}

	tampered := bytes.Replace(raw, []byte("2026-12-01T00:00:00Z"), []byte("2026-12-02T00:00:00Z"), 1)
	if _, err := DecryptBinary(tampered, []age.Identity{id}); err == nil {
		t.Fatal("expected MAC verification failure on tampered file")
	}
}
