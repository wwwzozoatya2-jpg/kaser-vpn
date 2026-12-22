"""Keep Selector.SelectOutbound from blocking on closing old outbound connections.

Applied to the core checkout at build time, after patch_log_rotation.py. Idempotent: re-running
on an already-patched checkout is a no-op; missing anchors exit non-zero so CI never continues
with a half-applied patch.

- common/interrupt/group.go: adds InterruptAsync, which detaches matching connections under the
  mutex synchronously (so newly dialed connections on the new outbound are never killed by the
  previous switch), then closes the detached closers in a goroutine.
- protocol/group/selector.go: calls InterruptAsync from Selector.SelectOutbound while keeping
  Interrupt synchronous for existing tests and shutdown callers.
"""
import pathlib


def patch_once(path, marker, old, new):
    p = pathlib.Path(path)
    text = p.read_text()
    if marker in text:
        print("already patched", path)
        return
    if old not in text:
        raise SystemExit("pattern not found in %s: %r" % (path, old[:70]))
    p.write_text(text.replace(old, new, 1))
    print("patched", path)


patch_once(
    "hiddify-sing-box/common/interrupt/group.go",
    "func (g *Group) InterruptAsync(",
    "\tfor _, closer := range closers {\n"
    "\t\tcloser.Close()\n"
    "\t}\n"
    "}\n",
    "\tfor _, closer := range closers {\n"
    "\t\tcloser.Close()\n"
    "\t}\n"
    "}\n"
    "\n"
    "// InterruptAsync removes matching connections synchronously under the lock so connections\n"
    "// opened after a selector swap are never closed by the previous switch, then closes the old\n"
    "// ones in the background so SelectOutbound cannot block on hanging dials or sockets.\n"
    "func (g *Group) InterruptAsync(interruptExternalConnections bool) {\n"
    "\tg.access.Lock()\n"
    "\tvar closers []io.Closer\n"
    "\tfor element := g.connections.Front(); element != nil; {\n"
    "\t\tnextElement := element.Next()\n"
    "\t\tif !element.Value.isExternal || interruptExternalConnections {\n"
    "\t\t\tclosers = append(closers, element.Value.conn)\n"
    "\t\t\tg.connections.Remove(element)\n"
    "\t\t}\n"
    "\t\telement = nextElement\n"
    "\t}\n"
    "\tg.access.Unlock()\n"
    "\tif len(closers) == 0 {\n"
    "\t\treturn\n"
    "\t}\n"
    "\tgo func() {\n"
    "\t\tfor _, closer := range closers {\n"
    "\t\t\t_ = closer.Close()\n"
    "\t\t}\n"
    "\t}()\n"
    "}\n",
)

patch_once(
    "hiddify-sing-box/protocol/group/selector.go",
    "s.interruptGroup.InterruptAsync(s.interruptExternalConnections)",
    "\ts.interruptGroup.Interrupt(s.interruptExternalConnections)\n",
    "\ts.interruptGroup.InterruptAsync(s.interruptExternalConnections)\n",
)
