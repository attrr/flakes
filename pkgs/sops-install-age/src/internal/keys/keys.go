package keys

import (
	"bytes"
	"fmt"
	"os"
	"strings"

	"filippo.io/age"
)

func Load(ageKeyFile string) ([]age.Identity, error) {
	var ids []age.Identity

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
		return nil, fmt.Errorf("no usable age keys found")
	}
	return ids, nil
}
