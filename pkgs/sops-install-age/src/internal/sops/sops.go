package sops

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/sha512"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"hash"
	"io"
	"os"
	"regexp"
	"strings"

	"filippo.io/age"
	"filippo.io/age/armor"
	"gopkg.in/yaml.v3"
)

type AgeEntry struct {
	Recipient string `json:"recipient" yaml:"recipient"`
	Enc       string `json:"enc" yaml:"enc"`
}

type Metadata struct {
	Age               []AgeEntry `json:"age" yaml:"age"`
	LastModified      string     `json:"lastmodified" yaml:"lastmodified"`
	MAC               string     `json:"mac" yaml:"mac"`
	MACOnlyEncrypted  bool       `json:"mac_only_encrypted" yaml:"mac_only_encrypted"`
	UnencryptedSuffix string     `json:"unencrypted_suffix" yaml:"unencrypted_suffix"`
}

type BinaryFile struct {
	Data string   `json:"data"`
	Sops Metadata `json:"sops"`
}

type Document struct {
	format string
	binary []byte
	root   *yaml.Node
}

var encPattern = regexp.MustCompile(
	`^ENC\[AES256_GCM,data:([^,]*),iv:([^,]+),tag:([^,]+),type:([^\]]+)\]$`,
)

func DecryptFile(filePath, format string, ids []age.Identity) (*Document, error) {
	raw, err := os.ReadFile(filePath)
	if err != nil {
		return nil, err
	}
	switch format {
	case "binary":
		return DecryptBinary(raw, ids)
	case "yaml", "json", "":
		return DecryptStructured(raw, format, ids)
	default:
		return nil, fmt.Errorf("unsupported sops format: %q", format)
	}
}

func DecryptBinary(raw []byte, ids []age.Identity) (*Document, error) {
	var f BinaryFile
	if err := json.Unmarshal(raw, &f); err != nil {
		return nil, fmt.Errorf("parse binary sops json: %w", err)
	}
	dataKey, err := unwrapDataKey(f.Sops.Age, ids)
	if err != nil {
		return nil, err
	}
	plain, _, err := decryptENC(dataKey, f.Data, "data:")
	if err != nil {
		return nil, err
	}
	sum := sha512.Sum512(plain)
	if err := verifyMAC(dataKey, f.Sops, sum[:]); err != nil {
		return nil, err
	}
	return &Document{format: "binary", binary: plain}, nil
}

func DecryptStructured(raw []byte, format string, ids []age.Identity) (*Document, error) {
	var doc yaml.Node
	if err := yaml.Unmarshal(raw, &doc); err != nil {
		return nil, fmt.Errorf("parse %s sops file: %w", format, err)
	}
	if doc.Kind != yaml.DocumentNode || len(doc.Content) == 0 {
		return nil, errors.New("empty sops document")
	}
	root := doc.Content[0]
	if root.Kind != yaml.MappingNode {
		return nil, errors.New("sops root must be a mapping")
	}

	var meta Metadata
	var filtered []*yaml.Node
	for i := 0; i+1 < len(root.Content); i += 2 {
		k, v := root.Content[i], root.Content[i+1]
		if k.Value == "sops" {
			if err := v.Decode(&meta); err != nil {
				return nil, fmt.Errorf("decode sops metadata: %w", err)
			}
			continue
		}
		filtered = append(filtered, k, v)
	}
	root.Content = filtered

	dataKey, err := unwrapDataKey(meta.Age, ids)
	if err != nil {
		return nil, err
	}

	h := sha512.New()
	if err := decryptNode(dataKey, root, "", meta.MACOnlyEncrypted, h); err != nil {
		return nil, err
	}
	if err := verifyMAC(dataKey, meta, h.Sum(nil)); err != nil {
		return nil, err
	}
	return &Document{format: format, root: root}, nil
}

func (d *Document) Extract(key string) ([]byte, error) {
	if d.format == "binary" {
		return d.binary, nil
	}
	if key == "" {
		if d.format == "json" {
			var v any
			if err := d.root.Decode(&v); err != nil {
				return nil, err
			}
			return json.MarshalIndent(v, "", "  ")
		}
		return yaml.Marshal(d.root)
	}

	cur := d.root
	for _, part := range strings.Split(key, "/") {
		if cur.Kind != yaml.MappingNode {
			return nil, fmt.Errorf("key %q: cannot traverse non-mapping at %q", key, part)
		}
		var next *yaml.Node
		for i := 0; i+1 < len(cur.Content); i += 2 {
			if cur.Content[i].Value == part {
				next = cur.Content[i+1]
				break
			}
		}
		if next == nil {
			return nil, fmt.Errorf("key %q not found (missing %q)", key, part)
		}
		cur = next
	}
	if cur.Kind == yaml.ScalarNode {
		return []byte(cur.Value), nil
	}
	if d.format == "json" {
		var v any
		if err := cur.Decode(&v); err != nil {
			return nil, err
		}
		return json.Marshal(v)
	}
	return yaml.Marshal(cur)
}

func unwrapDataKey(entries []AgeEntry, ids []age.Identity) ([]byte, error) {
	if len(entries) == 0 {
		return nil, errors.New("sops file has no age recipients")
	}
	var lastErr error
	for _, entry := range entries {
		var r io.Reader = strings.NewReader(entry.Enc)
		if strings.Contains(entry.Enc, "-----BEGIN AGE ENCRYPTED FILE-----") {
			r = armor.NewReader(r)
		}
		dec, err := age.Decrypt(r, ids...)
		if err != nil {
			lastErr = err
			continue
		}
		key, err := io.ReadAll(dec)
		if err != nil {
			lastErr = err
			continue
		}
		if len(key) != 32 {
			return nil, fmt.Errorf("unexpected sops data key length: %d", len(key))
		}
		return key, nil
	}
	return nil, fmt.Errorf("failed to decrypt sops age data key: %w", lastErr)
}

func decryptENC(dataKey []byte, encVal, aad string) ([]byte, string, error) {
	m := encPattern.FindStringSubmatch(encVal)
	if m == nil {
		return nil, "", fmt.Errorf("invalid sops ENC[...] value")
	}
	ciphertext, err := base64.StdEncoding.DecodeString(m[1])
	if err != nil {
		return nil, "", fmt.Errorf("decode data: %w", err)
	}
	iv, err := base64.StdEncoding.DecodeString(m[2])
	if err != nil {
		return nil, "", fmt.Errorf("decode iv: %w", err)
	}
	tag, err := base64.StdEncoding.DecodeString(m[3])
	if err != nil {
		return nil, "", fmt.Errorf("decode tag: %w", err)
	}
	valType := m[4]

	block, err := aes.NewCipher(dataKey)
	if err != nil {
		return nil, "", err
	}
	gcm, err := cipher.NewGCMWithNonceSize(block, len(iv))
	if err != nil {
		return nil, "", err
	}
	combined := make([]byte, 0, len(ciphertext)+len(tag))
	combined = append(combined, ciphertext...)
	combined = append(combined, tag...)

	plain, err := gcm.Open(nil, iv, combined, []byte(aad))
	if err != nil {
		return nil, "", fmt.Errorf("aes-gcm open (aad=%q): %w", aad, err)
	}
	return plain, valType, nil
}

func verifyMAC(dataKey []byte, meta Metadata, computedHash []byte) error {
	if meta.MAC == "" {
		return fmt.Errorf("missing sops.mac")
	}
	expectedHex, _, err := decryptENC(dataKey, meta.MAC, meta.LastModified)
	if err != nil {
		return fmt.Errorf("decrypt sops.mac: %w", err)
	}
	actualHex := strings.ToUpper(hex.EncodeToString(computedHash))
	if subtle.ConstantTimeCompare([]byte(actualHex), bytes.ToUpper(expectedHex)) != 1 {
		return fmt.Errorf("sops MAC mismatch")
	}
	return nil
}

func decryptNode(dataKey []byte, n *yaml.Node, aad string, macOnlyEncrypted bool, macHash hash.Hash) error {
	switch n.Kind {
	case yaml.MappingNode:
		for i := 0; i+1 < len(n.Content); i += 2 {
			k, v := n.Content[i], n.Content[i+1]
			childAAD := aad + k.Value + ":"
			if err := decryptNode(dataKey, v, childAAD, macOnlyEncrypted, macHash); err != nil {
				return err
			}
		}
	case yaml.SequenceNode:
		for _, item := range n.Content {
			if err := decryptNode(dataKey, item, aad, macOnlyEncrypted, macHash); err != nil {
				return err
			}
		}
	case yaml.ScalarNode:
		if n.Tag == "!!null" {
			return nil
		}
		if strings.HasPrefix(n.Value, "ENC[") {
			plain, valType, err := decryptENC(dataKey, n.Value, aad)
			if err != nil {
				return err
			}
			macHash.Write(plain)
			n.Value = string(plain)
			switch valType {
			case "int":
				n.Tag = "!!int"
			case "float":
				n.Tag = "!!float"
			case "bool":
				n.Tag = "!!bool"
			default:
				n.Tag = "!!str"
			}
		} else if !macOnlyEncrypted {
			macHash.Write([]byte(n.Value))
		}
	}
	return nil
}
