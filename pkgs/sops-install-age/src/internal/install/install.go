package install

import (
	"bytes"
	"crypto/sha256"
	"fmt"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"syscall"

	"filippo.io/age"

	"sops-install-age/internal/sops"
)

type SecretSpec struct {
	Name         string   `json:"name"`
	Key          string   `json:"key"`
	Path         string   `json:"path"`
	SopsFile     string   `json:"sopsFile"`
	Format       string   `json:"format"`
	Mode         string   `json:"mode"`
	Owner        string   `json:"owner"`
	Group        string   `json:"group"`
	UID          int      `json:"uid"`
	GID          int      `json:"gid"`
	RestartUnits []string `json:"restartUnits"`
	ReloadUnits  []string `json:"reloadUnits"`
}

type Manifest struct {
	SecretsMountPoint string       `json:"secretsMountPoint"`
	SymlinkPath       string       `json:"symlinkPath"`
	SSHKeyPaths       []string     `json:"sshKeyPaths"`
	AgeKeyFile        string       `json:"ageKeyFile"`
	InitctlPath       string       `json:"initctlPath"`
	Secrets           []SecretSpec `json:"secrets"`
}

type Result struct {
	Generation   int
	RestartUnits []string
	ReloadUnits  []string
}

func Apply(m Manifest, ids []age.Identity, doChown bool) (*Result, error) {
	if m.SecretsMountPoint == "" {
		m.SecretsMountPoint = "/run/secrets.d"
	}
	if m.SymlinkPath == "" {
		m.SymlinkPath = "/run/secrets"
	}

	if err := os.MkdirAll(m.SecretsMountPoint, 0o751); err != nil {
		return nil, err
	}
	_ = os.Chmod(m.SecretsMountPoint, 0o751)

	lockFile, err := os.OpenFile(filepath.Join(m.SecretsMountPoint, ".lock"), os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, fmt.Errorf("open secrets lock: %w", err)
	}
	defer lockFile.Close()
	if err := syscall.Flock(int(lockFile.Fd()), syscall.LOCK_EX); err != nil {
		return nil, fmt.Errorf("lock secrets dir: %w", err)
	}
	defer syscall.Flock(int(lockFile.Fd()), syscall.LOCK_UN)

	prevGen, prevDir := currentGen(m.SymlinkPath, m.SecretsMountPoint)
	nextGen := prevGen + 1
	nextDir := filepath.Join(m.SecretsMountPoint, strconv.Itoa(nextGen))
	if err := os.RemoveAll(nextDir); err != nil {
		return nil, err
	}
	if err := os.MkdirAll(nextDir, 0o751); err != nil {
		return nil, err
	}
	_ = os.Chmod(nextDir, 0o751)

	cache := make(map[string]*sops.Document)
	restartSet := make(map[string]struct{})
	reloadSet := make(map[string]struct{})

	symlinkPrefix := filepath.Clean(m.SymlinkPath) + string(os.PathSeparator)

	for _, s := range m.Secrets {
		cacheKey := s.Format + "\x00" + s.SopsFile
		doc, ok := cache[cacheKey]
		if !ok {
			var err error
			doc, err = sops.DecryptFile(s.SopsFile, s.Format, ids)
			if err != nil {
				return nil, fmt.Errorf("secret %q (%s): %w", s.Name, s.SopsFile, err)
			}
			cache[cacheKey] = doc
		}

		plain, err := doc.Extract(s.Key)
		if err != nil {
			return nil, fmt.Errorf("secret %q: %w", s.Name, err)
		}

		mode, err := parseMode(s.Mode)
		if err != nil {
			return nil, fmt.Errorf("secret %q: %w", s.Name, err)
		}
		var uid, gid int
		if doChown {
			uid, gid, err = resolveOwnerGroup(s)
			if err != nil {
				return nil, fmt.Errorf("secret %q: %w", s.Name, err)
			}
		}

		cleanPath := filepath.Clean(s.Path)
		var dst, oldPath string
		if rel, ok := strings.CutPrefix(cleanPath, symlinkPrefix); ok {
			dst = filepath.Join(nextDir, rel)
			if prevDir != "" {
				oldPath = filepath.Join(prevDir, rel)
			}
		} else {
			dst = cleanPath
			oldPath = cleanPath
		}

		newSum := sha256.Sum256(plain)
		changed := false
		if prevDir != "" && oldPath != "" {
			oldSum, existed := fileSHA256(oldPath)
			if !existed || !bytes.Equal(oldSum, newSum[:]) {
				changed = true
			}
		}

		if err := writeSecretFile(dst, plain, mode, uid, gid, doChown); err != nil {
			return nil, fmt.Errorf("write secret %q: %w", s.Name, err)
		}

		if changed {
			for _, u := range s.RestartUnits {
				restartSet[strings.TrimSuffix(u, ".service")] = struct{}{}
			}
			for _, u := range s.ReloadUnits {
				reloadSet[strings.TrimSuffix(u, ".service")] = struct{}{}
			}
		}
	}

	if err := atomicSymlink(nextDir, m.SymlinkPath); err != nil {
		return nil, fmt.Errorf("update symlink %q: %w", m.SymlinkPath, err)
	}

	if entries, err := os.ReadDir(m.SecretsMountPoint); err == nil {
		keep := strconv.Itoa(nextGen)
		for _, e := range entries {
			if e.Name() != keep && e.Name() != ".lock" {
				_ = os.RemoveAll(filepath.Join(m.SecretsMountPoint, e.Name()))
			}
		}
	}

	res := &Result{Generation: nextGen}
	for u := range restartSet {
		res.RestartUnits = append(res.RestartUnits, u)
	}
	for u := range reloadSet {
		if _, inRestart := restartSet[u]; !inRestart {
			res.ReloadUnits = append(res.ReloadUnits, u)
		}
	}
	sort.Strings(res.RestartUnits)
	sort.Strings(res.ReloadUnits)
	return res, nil
}

func NotifyFinit(initctlPath string, res *Result) {
	if len(res.RestartUnits) == 0 && len(res.ReloadUnits) == 0 {
		return
	}
	if _, err := os.Stat("/run/finit/socket"); err != nil {
		return
	}
	if initctlPath == "" {
		initctlPath = "initctl"
	}
	for _, u := range res.RestartUnits {
		cmd := exec.Command(initctlPath, "restart", u)
		cmd.Stdout = os.Stderr
		cmd.Stderr = os.Stderr
		if err := cmd.Run(); err != nil {
			fmt.Fprintf(os.Stderr, "sops-install-age: warning: initctl restart %s: %v\n", u, err)
		}
	}
	for _, u := range res.ReloadUnits {
		cmd := exec.Command(initctlPath, "reload", u)
		cmd.Stdout = os.Stderr
		cmd.Stderr = os.Stderr
		if err := cmd.Run(); err != nil {
			fmt.Fprintf(os.Stderr, "sops-install-age: warning: initctl reload %s: %v\n", u, err)
		}
	}
}

func resolveOwnerGroup(s SecretSpec) (int, int, error) {
	uid, gid := s.UID, s.GID
	if s.Owner != "" {
		u, err := user.Lookup(s.Owner)
		if err != nil {
			return 0, 0, fmt.Errorf("lookup user %q: %w", s.Owner, err)
		}
		uid, err = strconv.Atoi(u.Uid)
		if err != nil {
			return 0, 0, err
		}
		if s.Group == "" && s.GID == 0 {
			gid, err = strconv.Atoi(u.Gid)
			if err != nil {
				return 0, 0, err
			}
		}
	}
	if s.Group != "" {
		g, err := user.LookupGroup(s.Group)
		if err != nil {
			return 0, 0, fmt.Errorf("lookup group %q: %w", s.Group, err)
		}
		gid, err = strconv.Atoi(g.Gid)
		if err != nil {
			return 0, 0, err
		}
	}
	return uid, gid, nil
}

func parseMode(modeStr string) (os.FileMode, error) {
	if modeStr == "" {
		return 0o400, nil
	}
	v, err := strconv.ParseUint(modeStr, 8, 32)
	if err != nil {
		return 0, fmt.Errorf("invalid mode %q: %w", modeStr, err)
	}
	return os.FileMode(v), nil
}

func currentGen(symlinkPath, mountPoint string) (int, string) {
	target, err := os.Readlink(symlinkPath)
	if err != nil {
		return 0, ""
	}
	if !filepath.IsAbs(target) {
		target = filepath.Join(filepath.Dir(symlinkPath), target)
	}
	cleanTarget := filepath.Clean(target)
	cleanMount := filepath.Clean(mountPoint)
	if filepath.Dir(cleanTarget) != cleanMount {
		return 0, cleanTarget
	}
	gen, err := strconv.Atoi(filepath.Base(cleanTarget))
	if err != nil {
		return 0, cleanTarget
	}
	return gen, cleanTarget
}

func fileSHA256(path string) ([]byte, bool) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, false
	}
	sum := sha256.Sum256(data)
	return sum[:], true
}

func atomicSymlink(target, linkPath string) error {
	if err := os.MkdirAll(filepath.Dir(linkPath), 0o755); err != nil {
		return err
	}
	tmp := filepath.Join(
		filepath.Dir(linkPath),
		fmt.Sprintf(".%s.tmp.%d", filepath.Base(linkPath), os.Getpid()),
	)
	_ = os.Remove(tmp)
	if err := os.Symlink(target, tmp); err != nil {
		return err
	}
	return os.Rename(tmp, linkPath)
}

func writeSecretFile(dst string, data []byte, mode os.FileMode, uid, gid int, chown bool) error {
	if err := os.MkdirAll(filepath.Dir(dst), 0o751); err != nil {
		return err
	}
	tmp := filepath.Join(
		filepath.Dir(dst),
		fmt.Sprintf(".%s.tmp.%d", filepath.Base(dst), os.Getpid()),
	)
	f, err := os.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o600)
	if err != nil {
		return err
	}
	if _, err := f.Write(data); err != nil {
		f.Close()
		_ = os.Remove(tmp)
		return err
	}
	if err := f.Close(); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	if chown {
		if err := os.Chown(tmp, uid, gid); err != nil {
			_ = os.Remove(tmp)
			return fmt.Errorf("chown %q to %d:%d: %w", dst, uid, gid, err)
		}
	}
	if err := os.Chmod(tmp, mode); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	return os.Rename(tmp, dst)
}
