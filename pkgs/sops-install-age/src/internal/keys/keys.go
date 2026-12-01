package keys

import (
	"bytes"
	"fmt"
	"os"
	"strings"

	"filippo.io/age"
	sshtoage "github.com/Mic92/ssh-to-age"
)

func Load(sshKeyPaths []string, ageKeyFile string) ([]age.Identity, error) {
	var ids []age.Identity

	for _, p := range sshKeyPaths {
		if p == "" {
			continue
		}
		raw, err := os.ReadFile(p)
		if err != nil {
			if os.IsNotExist(err) {
				continue
			}
			return nil, fmt.Errorf("read ssh key %q: %w", p, err)
		}
		ageKey, _, err := sshtoage.SSHPrivateKeyToAge(raw, nil)
		if err != nil {
			return nil, fmt.Errorf("convert ssh key %q to age: %w", p, err)
		}
		id, err := age.ParseX25519Identity(*ageKey)
		if err != nil {
			return nil, fmt.Errorf("parse converted age key from %q: %w", p, err)
		}
		ids = append(ids, id)
	}

	if ageKeyFile != "" {
		raw, err := os.ReadFile(ageKeyFile)
		if err != nil {
			return nil, fmt.Errorf("read age key file %q: %w", ageKeyFile, err)
		}
		parsed, err := age.ParseIdentities(bytes.NewReader(raw))
		if err != nil {
			return nil, fmt.Errorf("parse age key file %q: %w", ageKeyFile, err)
		}
		ids = append(ids, parsed...)
	}

	if envKeys := os.Getenv("SOPS_AGE_KEY"); envKeys != "" {
		parsed, err := age.ParseIdentities(strings.NewReader(envKeys))
		if err != nil {
			return nil, fmt.Errorf("parse SOPS_AGE_KEY: %w", err)
		}
		ids = append(ids, parsed...)
	}

	if len(ids) == 0 {
		return nil, fmt.Errorf("no usable age or ssh ed25519 keys found")
	}
	return ids, nil
}
