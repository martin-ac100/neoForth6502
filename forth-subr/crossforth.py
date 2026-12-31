#!/usr/bin/env python3
"""crossforth.py -- host-side cross-compiler for the subroutine-threaded
Neo6502 Forth (forth-subr).

Reads one or more ``.fth`` source files in command-line order and emits
64tass assembly for the *generated dictionary* to stdout (the Makefile
redirects it to ``dict_generated.asm``, which ``main.asm`` .includes after
``runtime.asm``).  A human-readable word manifest (name, flags, body size)
goes to stderr for DESIGN.md.

Contract authority: ``INTERFACE.md`` in this directory.  Summary of what is
emitted:

* Dictionary headers ``[link:2][len:1][name][cfa:2]`` (len bit6 $40 =
  immediate, bit7 $80 = colon).  The first generated header links to
  ``DICT_END`` (end of the static runtime dictionary); every later header
  links to the previous generated header's label.
* Bodies are plain 6502 code: ``JSR <W_* primitive>``, inline literal pushes
  (``LDA #<n / STA SVL / LDA #>n / STA SVH / JSR PUSH``), branch sequences
  (``JSR W_0BRANCH16`` / ``JSR W_BRANCH16`` / ``JSR W_DO`` / ``JSR W_LOOP``
  each followed by a ``.word`` target cell) and a final ``RTS``.  No NEXT,
  no instruction pointer, no Forth return stack.
* Labels: ``H_<NAME>`` header, ``G_<NAME>`` body entry (the CFA),
  ``G_<NAME>_B`` the DOES> runtime body of a CREATE, ``D_<NAME>`` data
  field (VARIABLE / CREATE), ``L<n>`` branch landing points, ``B<n>`` loop
  start.  Non-alphanumeric characters in names become ``_`` in labels.
* The output ends with ``GEN_END:`` (boot sets DP = GEN_END) followed by
  ``GEN_LAST: .word <last generated header label>`` (boot loads LAST from
  that cell; ``.word DICT_END`` when there are no generated headers).

Compile-time features:

* Control flow: IF/ELSE/THEN, BEGIN/UNTIL, DO/LOOP.  DO emits ``JSR W_DO``
  plus a body-start cell; LOOP emits ``JSR W_LOOP`` plus the patched target
  cell referencing the same body start.  ``I``/``J`` compile to
  ``JSR W_I``/``JSR W_J``.  Branch targets are emitted as ``.word <label>``
  references; 64tass resolves them, so no offset bookkeeping is needed.
* ``'`` compiles a literal push of the target word's body label (primitive
  W_* label or generated G_* label).  Word references must have been seen
  before (no forward references), except a definition may reference itself
  (recursion).
* Numbers: decimal by default; ``HEX``/``DEC`` tokens in the source switch
  the compiler's parse base (the runtime BASE at $0C is only for the REPL).
  ``$``-prefixed hex literals (``$0C``) are always hex.  A token is a number
  only if it parses fully in the current base (optional sign + digits), so
  ``-`` still resolves to the MINUS primitive and ``-5`` to literal -5.
* ``VARIABLE name`` -> header + stub pushing the data address + ``.fill 2,0``
  data field after the body.
* ``n CONSTANT name`` -> header + stub pushing the literal ``n``.
* ``CREATE name DOES> ... ;`` -> header + stub (push data address, JSR the
  DOES> body, RTS) + a fixed 2-byte data field + the DOES> body.
* ``; IMMEDIATE`` sets the $40 flag on the just-closed header.
* Comments: ``( ... )`` (nestable) and ``\\`` to end of line.

Unknown words at compile time are fatal: the message goes to stderr and the
process exits nonzero.

Usage::

    python3 crossforth.py lib/core.fth lib/io.fth lib/sched.fth \
        lib/repl.fth lib/fileio.fth > dict_generated.asm

See CROSSFORTH.md for the full grammar, codegen rules and limitations.
"""

import re
import sys

# ---------------------------------------------------------------------------
# Primitive symbol table (INTERFACE.md "Primitive labels").
#
# name -> assembly label, or None for words THIS compiler handles itself
# (control-flow immediates and definition words -- they are never emitted as
# JSRs).  Lookup is exact-match first, then case-insensitive, so both `ms`
# and `MS` resolve to W_MS while symbol primitives (+ - * @ ! ...) match
# exactly.
# ---------------------------------------------------------------------------
PRIMITIVES = {
    # stack manipulation
    "DUP": "W_DUP", "DROP": "W_DROP", "SWAP": "W_SWAP", "OVER": "W_OVER",
    "NIP": "W_NIP",
    # arithmetic
    "+": "W_PLUS", "-": "W_MINUS", "*": "W_STAR", "/MOD": "W_SLASHMOD",
    "NEGATE": "W_NEGATE",
    # compare / fetch / store / character IO
    "=": "W_EQ", "0=": "W_0EQ", "U<": "W_ULT",
    "@": "W_AT", "!": "W_STORE", "C@": "W_CFETCH", "C!": "W_CSTORE",
    "EMIT": "W_EMIT", "KEY": "W_KEY", "KEY?": "W_KEYQ", "MS?": "W_MSQ",
    # loop / branch runtime words (emitted by the compiler's DO/LOOP/IF/...)
    "DO": "W_DO", "LOOP": "W_LOOP", "I": "W_I", "J": "W_J",
    "BRANCH16": "W_BRANCH16", "0BRANCH16": "W_0BRANCH16",
    # scheduler primitives
    "ms": "W_MS", "TCB_INIT": "W_TCB_INIT",
    "TASK_EXIT": "TASK_EXIT",
    # interpreter services (used at runtime by the REPL / INCLUDE paths)
    "EXECUTE": "W_EXECUTE", "WORD": "W_WORD", "FIND": "W_FIND",
    "NUMBER": "W_NUMBER", "'": "W_TICK", ",": "W_COMMA",
    "LITERAL": "W_LITERAL", ":": "W_COLON", ";": "W_SEMI",
    "EXEC_LINE": "EXEC_LINE",
    # file IO (kernel group 3)
    "FOPEN": "W_FOPEN", "FCLOSE": "W_FCLOSE", "FREAD": "W_FREAD",
    "FWRITE": "W_FWRITE",
    # handled by this compiler (never JSR-emitted):
    "IF": None, "ELSE": None, "THEN": None, "BEGIN": None, "UNTIL": None,
    "VARIABLE": None, "CONSTANT": None, "CREATE": None, "DOES>": None,
    "IMMEDIATE": None, "HEX": None, "DEC": None,
}

# Words that may never be redefined by library sources (structural compiler
# words).  NOTE: HEX/DEC are deliberately NOT here -- io.fth defines runtime
# HEX/DEC colon words that poke the BASE byte; using HEX/DEC as a *token*
# anywhere still switches the compiler's parse base (see module docstring).
RESERVED = {"IF", "ELSE", "THEN", "BEGIN", "UNTIL", "VARIABLE", "CONSTANT",
            "CREATE", "DOES>", "IMMEDIATE", "DO", "LOOP", ":", ";"}

_HEX_DIGITS = set("0123456789abcdef")


class CrossForthError(Exception):
    """Fatal compile-time error; reported on stderr with a nonzero exit."""


def sanitize_label(name):
    """Map a Forth word name to a legal 64tass label suffix.

    Uppercases and replaces every character outside ASCII alphanumerics with
    ``_`` (64tass labels are safest as letters/digits/underscores).  An empty
    result becomes ``X``.  Distinct names can collide after sanitising (e.g.
    ``A-B`` vs ``A_B``); library sources avoid such names.
    """
    out = "".join(c if (c.isascii() and c.isalnum()) else "_" for c in name)
    out = out.upper()
    return out or "X"


class Compiler:
    """Single-pass compiler for .fth sources into 64tass assembly.

    Definitions compile into *records* (header info + body lines + data
    lines); nothing is emitted until :meth:`emit` runs.  The two-phase
    design exists because ``IMMEDIATE`` is only known after the ``;`` that
    closes a definition (i.e. after its header would naively have been
    written), and because unique fixup labels are resolved at emit time.

    Each record dict has::

        kind       "colon" | "variable" | "constant" | "create"
        name       the Forth word (source case preserved)
        flags      header length-byte flags (bit6 immediate, bit7 colon)
        body       [(asm_line, byte_size), ...]  body entry (the CFA)
        data       [(asm_line, byte_size), ...]  data field (var/create)
        body2      [(asm_line, byte_size), ...]  DOES> body (create only)
        label      G_<NAME>            (body entry / CFA)
        hdr_label  H_<NAME>            (header)
        data_label D_<NAME>            (data field)
        fixups     open control-flow fixups while compiling a body
    """

    def __init__(self):
        self.words = {}          # name -> record (case-sensitive)
        self.order = []          # records in definition order
        self.base = 10           # compiler parse base (HEX/DEC switch it)
        self.counter = 0         # unique suffix for L<n>/B<n> labels
        self.pending_const = None    # literal awaiting a CONSTANT
        self.pending_create = None   # (name, record) awaiting a DOES>
        self.open_def = None         # record being compiled (after ':')

    # ------------------------------------------------------------------
    # helpers
    # ------------------------------------------------------------------
    def new_label(self, prefix):
        """Return a fresh unique label such as ``L12`` or ``B3``."""
        self.counter += 1
        return "%s%d" % (prefix, self.counter)

    def emit_line(self, rec, key, line, size):
        """Append ``(line, size)`` to the record's given line list."""
        rec[key].append((line, size))

    def emit_body_line(self, rec, line, size):
        """Append a line to the record's *active* body list.

        The active list is ``body`` normally, or ``body2`` while a CREATE's
        DOES> body is being compiled (``body_target == "body2"``).
        """
        self.emit_line(rec, rec.get("body_target", "body"), line, size)

    def emit_push_literal(self, rec, value):
        """Emit the canonical numeric literal-push sequence for *value*.

        ``LDA #<n / STA SVL / LDA #>n / STA SVH / JSR PUSH`` (11 bytes:
        2+2+2+2+3) per INTERFACE.md.  The operand must be the FULL
        value: 64tass's `#<`/`#>` take the low/high byte of the
        operand itself, so emitting the pre-split bytes (`#<1` /
        `#%5` for $0501) assembles the high byte as 0 -- every
        literal >= $100 was silently wrong (e.g. $0501 -> $0001,
        $0680 -> $0080, $0330 -> $0030).
        """
        self.emit_body_line(rec, "        lda     #<%d" % value, 2)
        self.emit_body_line(rec, "        sta     SVL", 2)
        self.emit_body_line(rec, "        lda     #>%d" % value, 2)
        self.emit_body_line(rec, "        sta     SVH", 2)
        self.emit_body_line(rec, "        jsr     PUSH", 3)

    def emit_push_label(self, rec, label):
        """Emit a literal-push sequence whose value is a label's address.

        64tass resolves ``#<label`` / ``#>label`` at assembly time, so this
        works for forward-referenced generated labels and runtime W_* labels
        alike.  Used by ``'``, VARIABLE and CREATE stubs.
        """
        self.emit_body_line(rec, "        lda     #<%s" % label, 2)
        self.emit_body_line(rec, "        sta     SVL", 2)
        self.emit_body_line(rec, "        lda     #>%s" % label, 2)
        self.emit_body_line(rec, "        sta     SVH", 2)
        self.emit_body_line(rec, "        jsr     PUSH", 3)

    # ------------------------------------------------------------------
    # tokenizing
    # ------------------------------------------------------------------
    @staticmethod
    def tokenize(text):
        """Strip comments and split *text* into whitespace-delimited tokens.

        ``( ... )`` comments nest; ``\\`` runs to end of line.  A token ends
        at whitespace or at ``(``/``)``/``\\`` so ``TYPE ( addr count -- )``
        lexes as ``TYPE`` plus a comment.
        """
        out = []
        i, n = 0, len(text)
        depth = 0
        while i < n:
            c = text[i]
            if depth > 0:
                if c == "(":
                    depth += 1
                elif c == ")":
                    depth -= 1
                i += 1
                continue
            if c == "(":
                depth += 1
                i += 1
                continue
            if c == "\\":
                while i < n and text[i] != "\n":
                    i += 1
                continue
            if c.isspace():
                i += 1
                continue
            j = i
            while j < n and not text[j].isspace() and text[j] not in "()\\":
                j += 1
            if j > i:
                out.append(text[i:j])
            i = j
        return out

    # ------------------------------------------------------------------
    # number parsing
    # ------------------------------------------------------------------
    def parse_number(self, tok):
        """Parse *tok* as a literal in the current base, or return None.

        Accepted forms: ``$``-prefixed hex (``$FF``), or an optional sign
        followed by one or more digits valid in the current base (10 or 16).
        A bare sign is never a number (so ``-`` stays the MINUS primitive).
        Results are masked to 16 bits (two's-complement for negatives).
        """
        t = tok
        sign = 1
        if t[:1] in ("+", "-"):
            if len(t) == 1:
                return None
            sign = -1 if t[0] == "-" else 1
            t = t[1:]
        if t[:1] == "$":
            body = t[1:]
            if not body:
                return None
            try:
                val = int(body, 16)
            except ValueError:
                return None
        else:
            if not t:
                return None
            digits = "0123456789abcdef"[:self.base]
            if any(c.lower() not in digits for c in t):
                return None
            try:
                val = int(t, self.base)
            except ValueError:
                return None
        return (sign * val) & 0xFFFF

    # ------------------------------------------------------------------
    # word lookup
    # ------------------------------------------------------------------
    def lookup(self, name):
        """Resolve *name* to ``(kind, payload)`` or None (unknown).

        kind is ``"prim"`` (payload = W_* label), ``"word"`` (payload = the
        defined record) or ``"self"`` (payload = the record currently being
        compiled -- recursion).  Compiler-handled words (IF, VARIABLE, ...)
        resolve to None here: they are intercepted before lookup.
        """
        lbl = PRIMITIVES.get(name)
        if lbl is not None and name in PRIMITIVES:
            return ("prim", lbl)
        if name in self.words:
            return ("word", self.words[name])
        if self.open_def is not None and self.open_def["name"] == name:
            return ("self", self.open_def)
        up = name.upper()
        for k, v in PRIMITIVES.items():
            if v is not None and k.upper() == up:
                return ("prim", v)
        return None

    # ------------------------------------------------------------------
    # record creation
    # ------------------------------------------------------------------
    def new_record(self, kind, name, fname):
        """Create an unlinked record; rejects reserved/duplicate names."""
        if name in RESERVED:
            raise CrossForthError("%s: %s is a reserved compiler word"
                                  % (fname, name))
        if name in self.words:
            raise CrossForthError("%s: duplicate definition: %s" % (fname, name))
        rec = {
            "kind": kind,
            "name": name,
            "flags": 0x80 if kind == "colon" else 0x00,
            "body": [],
            "data": [],
            "body2": [],
            "label": "G_" + sanitize_label(name),
            "hdr_label": "H_" + sanitize_label(name),
            "data_label": "D_" + sanitize_label(name),
            "fixups": [],
        }
        self.words[name] = rec
        self.order.append(rec)
        return rec

    # ------------------------------------------------------------------
    # top-level driver
    # ------------------------------------------------------------------
    def compile_files(self, paths):
        """Compile every file in order; returns the record list."""
        for path in paths:
            try:
                with open(path, "r", encoding="utf-8") as f:
                    text = f.read()
            except OSError as e:
                raise CrossForthError("cannot read %s: %s" % (path, e))
            self.compile_stream(self.tokenize(text), path)
        if self.open_def is not None:
            raise CrossForthError("unterminated definition: %s"
                                  % self.open_def["name"])
        if self.pending_create is not None:
            raise CrossForthError(
                "CREATE %s was never followed by DOES>" % self.pending_create[0])

    def compile_stream(self, tokens, fname):
        """Compile one file's token stream.

        Top level accepts the definition words (``:``, VARIABLE, CONSTANT,
        CREATE, DOES>), the HEX/DEC base directives, and bare numbers (which
        only feed a following CONSTANT).  Inside a definition, every token
        compiles into the body.
        """
        idx, n = 0, len(tokens)
        while idx < n:
            tok = tokens[idx]
            idx += 1

            # ';' closes the open definition (it is the W_SEMI primitive at
            # top level, but inside a body it must terminate compilation,
            # so check it before dispatching to the body compiler).  An
            # IMMEDIATE token may only follow a definition-closing ';'.
            if tok == ";":
                if self.open_def is None:
                    raise CrossForthError("%s: ';' outside a definition" % fname)
                self.finish_definition(fname)
                if idx < n and tokens[idx] == "IMMEDIATE":
                    self.apply_immediate(fname)
                    idx += 1
                continue

            if self.open_def is not None:
                if tok == ":":
                    raise CrossForthError(
                        "%s: nested definition (: inside %s)"
                        % (fname, self.open_def["name"]))
                idx += self.compile_body_token(tok, fname, tokens, idx, n)
                continue

            # ---------------- top level ----------------
            if tok == ":":
                if idx >= n:
                    raise CrossForthError("%s: ':' without a name" % fname)
                self.new_record("colon", tokens[idx], fname)
                self.open_def = self.order[-1]
                idx += 1
            elif tok == "VARIABLE":
                if idx >= n:
                    raise CrossForthError("%s: VARIABLE without a name" % fname)
                self.do_variable(tokens[idx], fname)
                idx += 1
            elif tok == "CONSTANT":
                if self.pending_const is None:
                    raise CrossForthError(
                        "%s: CONSTANT without a preceding literal" % fname)
                if idx >= n:
                    raise CrossForthError("%s: CONSTANT without a name" % fname)
                self.do_constant(tokens[idx], self.pending_const, fname)
                self.pending_const = None
                idx += 1
            elif tok == "CREATE":
                if idx >= n:
                    raise CrossForthError("%s: CREATE without a name" % fname)
                self.do_create(tokens[idx], fname)
                idx += 1
            elif tok == "DOES>":
                if self.pending_create is None:
                    raise CrossForthError("%s: DOES> without CREATE" % fname)
                self.finish_create(fname)
            elif tok == "HEX":
                self.base = 16
            elif tok == "DEC":
                self.base = 10
            elif tok == "IMMEDIATE":
                raise CrossForthError("%s: IMMEDIATE without a preceding ';'"
                                      % fname)
            else:
                num = self.parse_number(tok)
                if num is not None:
                    # Top-level literal: remembered for a following CONSTANT.
                    self.pending_const = num
                else:
                    raise CrossForthError(
                        "%s: unknown word at top level: %s" % (fname, tok))

    # ------------------------------------------------------------------
    # body compilation (inside ': ... ;' or after DOES>)
    # ------------------------------------------------------------------
    def compile_body_token(self, tok, fname, tokens, idx, n):
        """Compile one token into the open definition.

        Returns the number of extra tokens consumed (1 for ``'``).
        Raises :class:`CrossForthError` on anything unknown or malformed.
        """
        rec = self.open_def

        # ---- numbers -> inline literal push ----
        num = self.parse_number(tok)
        if num is not None:
            self.emit_push_literal(rec, num)
            return 0

        # ---- base directives (compile-time only, emit nothing) ----
        if tok == "HEX":
            self.base = 16
            return 0
        if tok == "DEC":
            self.base = 10
            return 0

        # ---- control flow ----
        if tok == "IF":
            lbl = self.new_label("L")
            self.emit_body_line(rec, "        jsr     W_0BRANCH16", 3)
            self.emit_body_line(rec, "        .word   %s" % lbl, 2)
            rec["fixups"].append({"kind": "if", "label": lbl})
            return 0
        if tok == "ELSE":
            if not rec["fixups"] or rec["fixups"][-1]["kind"] != "if":
                raise CrossForthError("%s: ELSE without a matching IF" % fname)
            fx = rec["fixups"].pop()
            # Emit the BRANCH16 that skips the false branch (target patched
            # at THEN) FIRST, then land the IF's placeholder here: a false
            # IF condition must reach the first byte of the false branch,
            # not the BRANCH16 itself.
            b = self.new_label("L")
            self.emit_body_line(rec, "        jsr     W_BRANCH16", 3)
            self.emit_body_line(rec, "        .word   %s" % b, 2)
            self.emit_body_line(rec, "%s:" % fx["label"], 0)
            rec["fixups"].append({"kind": "else", "label": b})
            return 0
        if tok == "THEN":
            if not rec["fixups"] or rec["fixups"][-1]["kind"] not in ("if", "else"):
                raise CrossForthError("%s: THEN without a matching IF" % fname)
            fx = rec["fixups"].pop()
            self.emit_body_line(rec, "%s:" % fx["label"], 0)
            return 0
        if tok == "BEGIN":
            lbl = self.new_label("B")
            self.emit_body_line(rec, "%s:" % lbl, 0)
            rec["fixups"].append({"kind": "begin", "label": lbl})
            return 0
        if tok == "UNTIL":
            # The innermost open fixup must be the BEGIN this UNTIL closes.
            if not rec["fixups"] or rec["fixups"][-1]["kind"] != "begin":
                raise CrossForthError(
                    "%s: UNTIL without a matching BEGIN "
                    "(close any open IF/DO first)" % fname)
            fx = rec["fixups"].pop()
            self.emit_body_line(rec, "        jsr     W_0BRANCH16", 3)
            self.emit_body_line(rec, "        .word   %s" % fx["label"], 2)
            return 0
        if tok == "DO":
            # JSR W_DO + body-start cell; the landing label marks the first
            # byte of the loop body and is LOOP's jump target.
            lbl = self.new_label("B")
            self.emit_body_line(rec, "        jsr     W_DO", 3)
            self.emit_body_line(rec, "        .word   %s" % lbl, 2)
            self.emit_body_line(rec, "%s:" % lbl, 0)
            rec["fixups"].append({"kind": "do", "label": lbl})
            return 0
        if tok == "LOOP":
            if not rec["fixups"] or rec["fixups"][-1]["kind"] != "do":
                raise CrossForthError("%s: LOOP without a matching DO" % fname)
            fx = rec["fixups"].pop()
            self.emit_body_line(rec, "        jsr     W_LOOP", 3)
            self.emit_body_line(rec, "        .word   %s" % fx["label"], 2)
            return 0

        # ---- tick: literal push of a word's body label ----
        if tok == "'":
            if idx >= n:
                raise CrossForthError("%s: ' without a word" % fname)
            target = tokens[idx]
            res = self.lookup(target)
            if res is None:
                raise CrossForthError("%s: ' unknown word: %s" % (fname, target))
            kind, payload = res
            label = payload if kind == "prim" else payload["label"]
            self.emit_push_label(rec, label)
            return 1

        # ---- DOES> / IMMEDIATE are not legal inside a body here ----
        if tok == "DOES>":
            raise CrossForthError("%s: DOES> inside a definition" % fname)
        if tok == "IMMEDIATE":
            raise CrossForthError(
                "%s: IMMEDIATE inside a definition (use '; IMMEDIATE')" % fname)

        # ---- ordinary word ----
        res = self.lookup(tok)
        if res is None:
            raise CrossForthError("%s: unknown word: %s" % (fname, tok))
        kind, payload = res
        if kind == "prim":
            self.emit_body_line(rec, "        jsr     %s" % payload, 3)
        else:
            self.emit_body_line(rec, "        jsr     %s" % payload["label"], 3)
        return 0

    # ------------------------------------------------------------------
    # definition words
    # ------------------------------------------------------------------
    def do_variable(self, name, fname):
        """``VARIABLE name``: header + stub pushing the data address, then a
        2-byte zeroed data field after the body (INTERFACE.md)."""
        if self.open_def is not None:
            raise CrossForthError("%s: VARIABLE inside a definition" % fname)
        rec = self.new_record("variable", name, fname)
        self.emit_push_label(rec, rec["data_label"])
        self.emit_line(rec, "body", "        rts", 1)
        self.emit_line(rec, "data", "%s:" % rec["data_label"], 0)
        self.emit_line(rec, "data", "        .fill   2,0", 2)

    def do_constant(self, name, value, fname):
        """``n CONSTANT name``: header + stub pushing the literal *n*."""
        if self.open_def is not None:
            raise CrossForthError("%s: CONSTANT inside a definition" % fname)
        rec = self.new_record("constant", name, fname)
        self.emit_push_literal(rec, value)
        self.emit_line(rec, "body", "        rts", 1)

    def do_create(self, name, fname):
        """``CREATE name``: register the header now; the stub, data field and
        DOES> body are completed by :meth:`finish_create`."""
        if self.open_def is not None:
            raise CrossForthError("%s: CREATE inside a definition" % fname)
        rec = self.new_record("create", name, fname)
        self.pending_create = (name, rec)

    def finish_create(self, fname):
        """``DOES>`` after CREATE: emit the stub (push data address, JSR the
        DOES> body, RTS) and the fixed 2-byte data field, then open the
        record for DOES> body compilation (closed by ``;``).

        Per INTERFACE.md the data field is a fixed 2-byte cell (``.fill
        2,0``); there is no interim allocation syntax.
        """
        name, rec = self.pending_create
        self.pending_create = None
        body_label = rec["label"] + "_B"
        rec["does_label"] = body_label
        # stub = code field
        self.emit_push_label(rec, rec["data_label"])
        self.emit_line(rec, "body", "        jsr     %s" % body_label, 3)
        self.emit_line(rec, "body", "        rts", 1)
        # data field
        self.emit_line(rec, "data", "%s:" % rec["data_label"], 0)
        self.emit_line(rec, "data", "        .fill   2,0", 2)
        # subsequent tokens compile into body2 (the DOES> runtime body)
        self.open_def = rec
        rec["body_target"] = "body2"

    def finish_definition(self, fname):
        """Close the open definition: validate fixups, append the final RTS
        to whichever body list is active."""
        rec = self.open_def
        self.open_def = None
        for fx in rec["fixups"]:
            raise CrossForthError("%s: unclosed %s in %s"
                                  % (fname, fx["kind"].upper(), rec["name"]))
        target = rec.get("body_target", "body")
        self.emit_line(rec, target, "        rts", 1)
        rec.pop("body_target", None)

    def apply_immediate(self, fname):
        """``IMMEDIATE`` after ``;``: set the $40 flag on the last header."""
        if not self.order:
            raise CrossForthError("%s: IMMEDIATE without a definition" % fname)
        self.order[-1]["flags"] |= 0x40

    # ------------------------------------------------------------------
    # emission
    # ------------------------------------------------------------------
    def body_size(self, rec):
        """Total byte size of everything a record emits (stub + data + body)."""
        return (sum(sz for (_, sz) in rec["body"])
                + sum(sz for (_, sz) in rec["data"])
                + sum(sz for (_, sz) in rec["body2"]))

    def emit(self, out):
        """Write the generated-dictionary assembly to file object *out*.

        Order: all headers first (chained, first -> DICT_END), then each
        record's body/data/DOES>-body, then ``GEN_END:`` and the
        ``GEN_LAST:`` cell.  Headers precede bodies so the IMMEDIATE flag
        (known only after ``;``) is already baked into the length byte.
        """
        out.write("; dict_generated.asm -- generated by crossforth.py\n")
        out.write("; DO NOT EDIT: rebuild with make\n\n")
        prev = "DICT_END"
        for rec in self.order:
            name = rec["name"]
            if len(name) > 63:
                raise CrossForthError("name too long: %s" % name)
            out.write("; ---- %s ----\n" % name)
            out.write("%s:\n" % rec["hdr_label"])
            out.write("        .word   %s\n" % prev)
            out.write("        .byte   %d\n" % ((len(name) | rec["flags"]) & 0xFF))
            out.write('        .text   "%s"\n' % name)
            out.write("        .word   %s\n" % rec["label"])
            prev = rec["hdr_label"]

        out.write("\n; ---- bodies ----\n")
        for rec in self.order:
            out.write("%s:\n" % rec["label"])
            for line, _ in rec["body"]:
                out.write("%s\n" % line)
            if rec["kind"] in ("variable", "create"):
                for line, _ in rec["data"]:
                    out.write("%s\n" % line)
            if rec["kind"] == "create":
                out.write("%s:\n" % rec["does_label"])
                for line, _ in rec["body2"]:
                    out.write("%s\n" % line)

        out.write("\nGEN_END:\n")
        if self.order:
            out.write("GEN_LAST: .word %s\n" % self.order[-1]["hdr_label"])
        else:
            out.write("GEN_LAST: .word DICT_END\n")

    def manifest(self, err):
        """Write the word manifest (name, flags, body size, label) to *err*."""
        err.write("; crossforth manifest: name  flags  body-size  label\n")
        for rec in self.order:
            err.write("%-20s $%02X  %4d  %s\n"
                      % (rec["name"], rec["flags"], self.body_size(rec),
                         rec["label"]))


def main(argv):
    """CLI entry: compile the .fth files, assembly to stdout, manifest to
    stderr.  Returns the process exit code (nonzero on compile errors)."""
    if len(argv) < 2:
        sys.stderr.write("usage: crossforth.py file.fth [more.fth ...]\n")
        return 2
    c = Compiler()
    try:
        c.compile_files(argv[1:])
        c.emit(sys.stdout)
        c.manifest(sys.stderr)
    except CrossForthError as e:
        sys.stderr.write("crossforth: error: %s\n" % e)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))