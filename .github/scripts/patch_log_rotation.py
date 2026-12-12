"""Cap the core's own log file, so a tunnel left connected for days cannot grow it without limit.

Applied to the core checkout at build time, after patch_ssh_tls.py and
patch_local_proxy_status.py. Every anchor below must match exactly; a miss exits non-zero so the
build can never proceed with a half-applied patch.

The log file is opened once with O_APPEND and written through a single writer. This wraps that
writer in one that rotates the file when it reaches the cap: the file is closed, moved to
`<name>.1` (one previous file, replacing the one before it) and reopened. The line that filled the
file goes into the new one, so no line of the running session is dropped.
"""
import pathlib


def patch(path, pairs):
    p = pathlib.Path(path)
    t = p.read_text()
    for old, new in pairs:
        if old not in t:
            raise SystemExit("pattern not found in %s: %r" % (path, old[:70]))
        t = t.replace(old, new, 1)
    p.write_text(t)
    print("patched", path)


patch("hiddify-sing-box/log/observable.go", [
    (
        "\t\t\tf.writer = logFile\n\t\t\tf.file = logFile\n",
        "\t\t\tf.writer = newRotatingFile(logFile, f.filePath)\n"
        "\t\t\tf.file = logFile\n",
    ),
])

p = pathlib.Path("hiddify-sing-box/log/observable.go")
p.write_text(p.read_text() + '''
// maxLogBytes is how large the log file may get before it is rotated. A VPN stays connected for
// days: without a cap the file grew for as long as it ran.
const maxLogBytes = 8 << 20

// rotatingFile caps the log file at maxLogBytes and keeps one previous file beside it.
type rotatingFile struct {
	access sync.Mutex
	file   *os.File
	path   string
	size   int64
}

func newRotatingFile(file *os.File, path string) *rotatingFile {
	var size int64
	if info, err := file.Stat(); err == nil {
		size = info.Size()
	}
	return &rotatingFile{file: file, path: path, size: size}
}

func (r *rotatingFile) Write(p []byte) (int, error) {
	r.access.Lock()
	defer r.access.Unlock()
	if r.file == nil {
		return 0, os.ErrClosed
	}
	if r.size > 0 && r.size+int64(len(p)) > maxLogBytes {
		r.rotate()
	}
	if r.file == nil {
		return 0, os.ErrClosed
	}
	n, err := r.file.Write(p)
	r.size += int64(n)
	return n, err
}

// rotate keeps the file that filled up as "<name>.1", replacing the previous one, and starts a
// fresh file. The line that did not fit is written to the new file.
func (r *rotatingFile) rotate() {
	_ = r.file.Close()
	_ = os.Remove(r.path + ".1")
	if err := os.Rename(r.path, r.path+".1"); err != nil {
		// nothing was moved: the file stays as it is rather than being lost
		_ = os.Remove(r.path + ".1")
	}
	r.size = 0
	file, err := os.OpenFile(r.path, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644)
	if err != nil {
		r.file = nil
		return
	}
	r.file = file
}
''')
print("patched hiddify-sing-box/log/observable.go (rotating log)")
