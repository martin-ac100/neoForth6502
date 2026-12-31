"""Host-side regression tests for crossforth.py.

Run from the forth-subr directory::

    python3 -m unittest discover -s tests

Each test compiles a small .fth snippet in a temporary directory and checks
the emitted 64tass assembly (and, for error cases, the stderr/exit path of
``main``).  The tests fail on regressions: they pin the header layout, the
literal-push encoding, every control-flow patching rule, the definition-word
emissions and the unknown-word error.
"""

import io
import os
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, ROOT)

import crossforth  # noqa: E402


def compile_source(source):
    """Compile *source* through a temp .fth file; return the asm text."""
    with tempfile.TemporaryDirectory() as td:
        path = os.path.join(td, "t.fth")
        with open(path, "w", encoding="utf-8") as f:
            f.write(source)
        c = crossforth.Compiler()
        c.compile_files([path])
        buf = io.StringIO()
        c.emit(buf)
        return buf.getvalue()


def compile_main(source):
    """Compile via the CLI (main()); return (rc, stdout, stderr)."""
    with tempfile.TemporaryDirectory() as td:
        path = os.path.join(td, "t.fth")
        with open(path, "w", encoding="utf-8") as f:
            f.write(source)
        old_out, old_err = sys.stdout, sys.stderr
        sys.stdout, sys.stderr = io.StringIO(), io.StringIO()
        try:
            rc = crossforth.main(["crossforth.py", path])
            return rc, sys.stdout.getvalue(), sys.stderr.getvalue()
        finally:
            sys.stdout, sys.stderr = old_out, old_err


def body_of(asm, label):
    """Extract the assembly lines of body *label* until the next record
    boundary (a G_/D_/H_/GEN_ label, a comment, or a blank line).

    Embedded fixup labels (``L<n>:``, ``B<n>:``) are part of the body and do
    NOT terminate the extraction.
    """
    import re
    boundary = re.compile(r"^(G_|D_|H_|GEN_)|^;|^$")
    lines = asm.splitlines()
    out = []
    started = False
    for ln in lines:
        s = ln.strip()
        if s == "%s:" % label:
            started = True
            continue
        if started:
            if boundary.match(s):
                break
            out.append(s)
    return out


class TestHeaders(unittest.TestCase):
    """Header layout: [link:2][len:1][name][cfa:2], chaining rules."""

    def test_first_header_links_dict_end(self):
        asm = compile_source(": FOO 1 + ;")
        self.assertIn("H_FOO:", asm)
        # the first generated header must link to DICT_END
        idx = asm.index("H_FOO:")
        seg = asm[idx:idx + 200]
        self.assertIn(".word   DICT_END", seg)

    def test_header_chaining(self):
        asm = compile_source(": FOO 1 + ;\n: BAR 2 - ;")
        i_bar = asm.index("H_BAR:")
        seg = asm[i_bar:i_bar + 200]
        self.assertIn(".word   H_FOO", seg)

    def test_len_and_flags_and_cfa(self):
        # colon word FOO: len 3 | $80 = $83 = 131; cfa = G_FOO
        asm = compile_source(": FOO 1 + ;")
        i = asm.index("H_FOO:")
        seg = asm[i:i + 200].splitlines()
        self.assertEqual(seg[1].strip(), ".word   DICT_END")
        self.assertEqual(seg[2].strip(), ".byte   131")
        self.assertEqual(seg[3].strip(), '.text   "FOO"')
        self.assertEqual(seg[4].strip(), ".word   G_FOO")

    def test_non_colon_words_have_no_colon_bit(self):
        asm = compile_source("VARIABLE VAR12\n5 CONSTANT FIVE")
        i = asm.index("H_VAR12:")
        self.assertIn(".byte   5", asm[i:i + 120])   # len 5, no flags
        i = asm.index("H_FIVE:")
        self.assertIn(".byte   4", asm[i:i + 120])

    def test_gen_last_and_gen_end(self):
        asm = compile_source(": FOO 1 + ;")
        self.assertIn("GEN_END:", asm)
        self.assertIn("GEN_LAST: .word H_FOO", asm)

    def test_gen_last_with_no_words(self):
        # a source with no definitions at all still terminates correctly
        asm = compile_source("")
        self.assertIn("GEN_END:", asm)
        self.assertIn("GEN_LAST: .word DICT_END", asm)


class TestLiterals(unittest.TestCase):
    """Literal push encoding: LDA #<n / STA SVL / LDA #>n / STA SVH / JSR PUSH."""

    def test_literal_encoding(self):
        asm = compile_source(": FOO 42 ;")
        body = body_of(asm, "G_FOO")
        self.assertEqual(body, [
            "lda     #<42",
            "sta     SVL",
            "lda     #>42",
            "sta     SVH",
            "jsr     PUSH",
            "rts",
        ])

    def test_hex_literals_and_base_switch(self):
        asm = compile_source(": FOO $1F ;")
        self.assertIn("lda     #<31", asm)   # $1F is always hex: 31
        asm2 = compile_source("HEX\n: BAR 1F ;\nDEC\n: BAZ 25 ;")
        body = body_of(asm2, "G_BAR")
        self.assertEqual(body[0], "lda     #<31")   # 1F under HEX == 31
        body = body_of(asm2, "G_BAZ")
        self.assertEqual(body[0], "lda     #<25")   # DEC restored: 25 decimal

    def test_negative_literal(self):
        # -5 must not lex as MINUS then 5; it is one literal, 16-bit masked.
        asm = compile_source(": FOO -5 ;")
        body = body_of(asm, "G_FOO")
        # Full masked value: 64tass #</#>> take the bytes of the operand.
        self.assertEqual(body[0], "lda     #<65531")  # -5 & 0xFFFF = $FFFB
        self.assertEqual(body[2], "lda     #>65531")

    def test_minus_is_still_the_primitive(self):
        asm = compile_source(": FOO 1 - ;")
        body = body_of(asm, "G_FOO")
        self.assertEqual(body, [
            "lda     #<1",
            "sta     SVL",
            "lda     #>1",
            "sta     SVH",
            "jsr     PUSH",
            "jsr     W_MINUS",
            "rts",
        ])

    def test_tick_compiles_label_push(self):
        asm = compile_source(": SRC 1 + ;\n: DST ' SRC ;")
        body = body_of(asm, "G_DST")
        self.assertEqual(body, [
            "lda     #<G_SRC",
            "sta     SVL",
            "lda     #>G_SRC",
            "sta     SVH",
            "jsr     PUSH",
            "rts",
        ])

    def test_tick_primitive(self):
        asm = compile_source(": DST ' DUP ;")
        self.assertIn("lda     #<W_DUP", asm)

    def test_tick_unknown_word_errors(self):
        rc, _, err = compile_main(": DST ' NOPE ;")
        self.assertNotEqual(rc, 0)
        self.assertIn("NOPE", err)


class TestControlFlow(unittest.TestCase):
    """IF/ELSE/THEN, BEGIN/UNTIL, DO/LOOP patching."""

    def test_if_then(self):
        asm = compile_source(": FOO DUP IF DROP THEN ;")
        body = body_of(asm, "G_FOO")
        # jsr W_DUP / jsr W_0BRANCH16 / .word L<n> / jsr W_DROP / L<n>: / rts
        self.assertEqual(body[0], "jsr     W_DUP")
        self.assertEqual(body[1], "jsr     W_0BRANCH16")
        m = body[2].split()
        self.assertEqual(m[0], ".word")
        lbl = m[1]
        self.assertEqual(body[3], "jsr     W_DROP")
        self.assertEqual(body[4], "%s:" % lbl)
        self.assertEqual(body[5], "rts")

    def test_if_else_then(self):
        asm = compile_source(": FOO DUP IF DROP ELSE 1 + THEN ;")
        body = body_of(asm, "G_FOO")
        # find the two branch instructions and the landing labels
        i0 = body.index("jsr     W_0BRANCH16")
        if_lbl = body[i0 + 1].split()[1]
        i1 = body.index("jsr     W_BRANCH16")
        else_lbl = body[i1 + 1].split()[1]
        # Layout: [0BRANCH .word if_lbl][true body][BRANCH .word else_lbl]
        # [if_lbl: <- start of FALSE branch][false body][else_lbl: <- end]
        # The IF-false landing label must immediately follow the BRANCH16
        # target cell (so a false condition reaches the false branch).
        self.assertEqual(body[i1 + 2], "%s:" % if_lbl)
        # THEN lands the BRANCH16 target after the false branch
        self.assertIn("%s:" % else_lbl, body)
        self.assertGreater(body.index("%s:" % else_lbl),
                           body.index("jsr     W_PLUS"))

    def test_begin_until(self):
        asm = compile_source(": FOO BEGIN DUP 0 = UNTIL ;")
        body = body_of(asm, "G_FOO")
        b_lbl = body[0].rstrip(":")
        self.assertTrue(b_lbl.startswith("B"))
        i = body.index("jsr     W_0BRANCH16")
        self.assertEqual(body[i + 1], ".word   %s" % b_lbl)

    def test_do_loop_body_start_patching(self):
        asm = compile_source(": FOO 0 DO I DROP LOOP ;")
        body = body_of(asm, "G_FOO")
        # literal 0, then jsr W_DO, .word B<n>, B<n>:, body, jsr W_LOOP, .word B<n>
        i = body.index("jsr     W_DO")
        self.assertEqual(body[i + 1].split()[0], ".word")
        b_lbl = body[i + 1].split()[1]
        self.assertEqual(body[i + 2], "%s:" % b_lbl)
        j = body.index("jsr     W_LOOP")
        self.assertEqual(body[j + 1], ".word   %s" % b_lbl)
        # I and J compile to JSR W_I / JSR W_J
        asm2 = compile_source(": BAR 0 DO I J + DROP LOOP ;")
        body2 = body_of(asm2, "G_BAR")
        self.assertIn("jsr     W_I", body2)
        self.assertIn("jsr     W_J", body2)

    def test_nested_if_inside_loop(self):
        asm = compile_source(
            ": FOO 0 DO DUP IF DROP THEN LOOP ;")
        body = body_of(asm, "G_FOO")
        self.assertEqual(body.count("jsr     W_DO"), 1)
        self.assertEqual(body.count("jsr     W_LOOP"), 1)
        self.assertEqual(body.count("jsr     W_0BRANCH16"), 1)

    def test_unclosed_if_errors(self):
        rc, _, err = compile_main(": FOO DUP IF DROP ;")
        self.assertNotEqual(rc, 0)
        self.assertIn("IF", err)

    def test_unclosed_begin_errors(self):
        rc, _, err = compile_main(": FOO BEGIN ;")
        self.assertNotEqual(rc, 0)

    def test_else_without_if_errors(self):
        rc, _, err = compile_main(": FOO ELSE ;")
        self.assertNotEqual(rc, 0)


class TestDefinitionWords(unittest.TestCase):
    """VARIABLE / CONSTANT / CREATE+DOES> / IMMEDIATE."""

    def test_variable(self):
        asm = compile_source("VARIABLE VAR1")
        # header
        i = asm.index("H_VAR1:")
        seg = asm[i:i + 120]
        self.assertIn('.text   "VAR1"', seg)
        self.assertIn(".word   G_VAR1", seg)
        # body pushes the data address, then RTS; data field after
        body = body_of(asm, "G_VAR1")
        self.assertEqual(body[0], "lda     #<D_VAR1")
        self.assertEqual(body[4], "jsr     PUSH")
        self.assertEqual(body[5], "rts")
        self.assertIn("D_VAR1:", asm)
        self.assertIn(".fill   2,0", asm)

    def test_constant(self):
        asm = compile_source("42 CONSTANT FORTY-TWO")
        body = body_of(asm, "G_FORTY_TWO")
        self.assertEqual(body[0], "lda     #<42")
        self.assertEqual(body[2], "lda     #>42")
        self.assertEqual(body[4], "jsr     PUSH")
        self.assertEqual(body[5], "rts")

    def test_constant_without_literal_errors(self):
        rc, _, err = compile_main("CONSTANT NOPE")
        self.assertNotEqual(rc, 0)
        self.assertIn("CONSTANT", err)

    def test_create_does(self):
        asm = compile_source("CREATE THING DOES> @ ;")
        # stub: push data address, JSR body, RTS
        body = body_of(asm, "G_THING")
        self.assertEqual(body[0], "lda     #<D_THING")
        self.assertEqual(body[4], "jsr     PUSH")
        self.assertEqual(body[5], "jsr     G_THING_B")
        self.assertEqual(body[6], "rts")
        # data field: 2 bytes
        self.assertIn("D_THING:", asm)
        # DOES> body ends with RTS
        b2 = body_of(asm, "G_THING_B")
        self.assertEqual(b2, ["jsr     W_AT", "rts"])

    def test_immediate_flag(self):
        asm = compile_source(": FOO 1 + ; IMMEDIATE")
        i = asm.index("H_FOO:")
        # len 3 | $80 (colon) | $40 (immediate) = $C3 = 195
        self.assertIn(".byte   195", asm[i:i + 120])

    def test_immediate_without_definition_errors(self):
        rc, _, err = compile_main("IMMEDIATE")
        self.assertNotEqual(rc, 0)


class TestSchedulerWords(unittest.TestCase):
    """0= is a primitive; PRIO! is a colon word; SPAWN-PRIO helper."""

    def test_0eq_is_a_primitive(self):
        asm = compile_source(": T DUP 0= ;")
        body = body_of(asm, "G_T")
        self.assertIn("jsr     W_0EQ", body)

    def test_task_exit_is_a_primitive(self):
        asm = compile_source(": T TASK_EXIT ;")
        self.assertIn("jsr     TASK_EXIT", body_of(asm, "G_T"))

    def test_spawn_prio_compiles_from_sched(self):
        # lib/sched.fth defines PRIO! (colon: 6 + !) and SPAWN-PRIO on
        # top of CREATE_TASK/PRIO! (needs core/io first, as in Makefile).
        c = crossforth.Compiler()
        c.compile_files([os.path.join(ROOT, "lib", "core.fth"),
                         os.path.join(ROOT, "lib", "io.fth"),
                         os.path.join(ROOT, "lib", "sched.fth")])
        buf = io.StringIO()
        c.emit(buf)
        asm = buf.getvalue()
        prio = body_of(asm, "G_PRIO_")
        self.assertIn("jsr     W_PLUS", prio)
        self.assertIn("jsr     W_STORE", prio)
        self.assertNotIn("W_PRIO_SET", asm)
        self.assertIn("H_SPAWN_PRIO:", asm)
        body = body_of(asm, "G_SPAWN_PRIO")
        self.assertIn("jsr     G_PRIO_", body)
        self.assertIn("jsr     G_CREATE_TASK", body)
        self.assertIn("jsr     G_ADD_TASK", body)


class TestErrors(unittest.TestCase):
    """Unknown words and malformed sources exit nonzero with stderr msgs."""

    def test_unknown_word_in_body(self):
        rc, _, err = compile_main(": FOO 1 NOPE + ;")
        self.assertNotEqual(rc, 0)
        self.assertIn("NOPE", err)

    def test_unknown_word_at_top_level(self):
        rc, _, err = compile_main("NOPE")
        self.assertNotEqual(rc, 0)
        self.assertIn("NOPE", err)

    def test_missing_file_errors(self):
        c = crossforth.Compiler()
        with self.assertRaises(crossforth.CrossForthError):
            c.compile_files(["/nonexistent/file.fth"])

    def test_unterminated_definition_errors(self):
        rc, _, err = compile_main(": FOO 1 +")
        self.assertNotEqual(rc, 0)

    def test_cli_main_exit_code(self):
        # main() must return nonzero for a bad file (subprocess-level check)
        with tempfile.TemporaryDirectory() as td:
            bad = os.path.join(td, "bad.fth")
            with open(bad, "w") as f:
                f.write(": FOO NOPE ;")
            r = subprocess.run(
                [sys.executable, os.path.join(ROOT, "crossforth.py"), bad],
                capture_output=True, text=True)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("NOPE", r.stderr)


class TestAssembleCheck(unittest.TestCase):
    """End-to-end: stub.asm + generated output must assemble with 64tass."""

    def test_assembles_with_64tass(self):
        import shutil
        if shutil.which("64tass") is None:
            self.skipTest("64tass not installed")
        with tempfile.TemporaryDirectory() as td:
            gen = os.path.join(td, "gen.asm")
            with open(gen, "w") as gf:
                r = subprocess.run(
                    [sys.executable, os.path.join(ROOT, "crossforth.py"),
                     os.path.join(ROOT, "lib", "core.fth"),
                     os.path.join(ROOT, "lib", "io.fth"),
                     os.path.join(ROOT, "lib", "sched.fth"),
                     os.path.join(ROOT, "lib", "repl.fth"),
                     os.path.join(ROOT, "lib", "fileio.fth")],
                    stdout=gf, stderr=subprocess.PIPE, text=True)
            self.assertEqual(r.returncode, 0, r.stderr)
            combined = os.path.join(td, "combined.asm")
            with open(combined, "w") as out:
                out.write(open(os.path.join(HERE, "stub.asm")).read())
                out.write(open(gen).read())
            neo = os.path.join(td, "stub.neo")
            a = subprocess.run(
                ["64tass", "--mw65c02", "--nostart", "--output=" + neo,
                 combined],
                capture_output=True, text=True)
            self.assertEqual(a.returncode, 0, a.stdout + a.stderr)
            self.assertTrue(os.path.exists(neo))


if __name__ == "__main__":
    unittest.main()