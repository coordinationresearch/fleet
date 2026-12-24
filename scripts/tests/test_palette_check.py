"""scripts/palette_check.py: a color outside Theme.swift fails however it's written; meanings, comments and strings pass."""
import contextlib
import io
import pathlib
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent))
import palette_check  # noqa: E402


def kinds(swift):
    return [(n, kind) for n, kind, _ in palette_check.findings(swift)]


class PaletteCheck(unittest.TestCase):
    def test_the_real_sources_pass(self):
        self.assertEqual(palette_check.check(palette_check.DEFAULT), [])

    def test_the_palette_is_the_only_file_left_out(self):
        self.assertTrue(palette_check.PALETTE.exists())
        self.assertTrue(kinds(palette_check.PALETTE.read_text(encoding="utf-8")))
        with tempfile.TemporaryDirectory() as d:
            other = pathlib.Path(d).resolve() / "Theme.swift"
            other.write_text("let c = Color.blue\n")
            self.assertEqual(len(palette_check.check([other])), 1)

    def test_a_stock_color_fails(self):
        for swift in (".fill(.purple)", "Color.blue", "Color(nsColor: .systemMint)", "NSColor.systemRed.setFill()", "UIColor.systemGray3",
                      "on ? .green : .secondary", "[.red, .clear]", "let c: Color = .orange", "PlatformColor.white", "SwiftUI.Color.pink",
                      "Color\n    .teal", "Color.accentColor", "return .indigo", "x ?? .brown", "NSColor.darkGray"):
            self.assertEqual([k for _, k in kinds(swift)], ["stock color"], swift)

    def test_a_color_literal_fails(self):
        for swift in ("Color(red: 1, green: 0, blue: 0)", "Color(\n    red: 1, green: 0, blue: 0)", "Color(white: 0.8)", "Color.init(hue: 0, saturation: 1, brightness: 1)",
                      "Color(.sRGB, red: 1, green: 0, blue: 0)", "NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)", "NSColor(name: nil) { _ in x }",
                      "UIColor { _ in x }", "PlatformColor(white: 0, alpha: 1)", "CGColor(red: 1, green: 0, blue: 0, alpha: 1)", 'Color("Brand")',
                      'let tint: Color = .init("Brand")', 'var tint: UIColor? = .init(named: "Brand")',
                      "let c: Color = .init(red: 1, green: 0, blue: 0)", "NSColor(calibratedWhite: 1, alpha: 1)", "#colorLiteral(red: 1, green: 0, blue: 0, alpha: 1)",
                      "PlatformColor.dynamic(\"x\", light: a, dark: b)"):
            self.assertEqual([k for _, k in kinds(swift)], ["color literal"], swift)

    def test_a_host_color_named_in_the_code_fails(self):
        self.assertEqual(kinds('MacsItem.hostColor("purple")'), [(1, "host color by name")])
        self.assertEqual(kinds('Color(nsColor: .named("purple"))'), [(1, "host color by name")])
        self.assertEqual(kinds("MacsItem.hostColor(mac.color)"), [])

    def test_meanings_and_system_materials_pass(self):
        for swift in ("Theme.green", "Theme.working.opacity(0.6)", "Color(nsColor: .barAmber)", "Color(nsColor: host.nsColor)", "NSColor.labelColor", ".primary",
                      "Color.secondary", "Color.clear", "Color(nsColor: .windowBackgroundColor)", "Self.red", "p.red", "sums().green", "cells[0].blue",
                      "Theme.heat(red: 1)", ".systemFont", "let red = 3", "f(green: g)", "let c: Color = pick(level)"):
            self.assertEqual(kinds(swift), [], swift)

    def test_comments_and_strings_pass_and_interpolated_code_does_not(self):
        self.assertEqual(kinds('// Color.red\n/* .blue /* .pink */ .teal */ let a = "Color.green \\" .mint"\nlet b = """\n  .orange " .red\n  """\nlet c = #"\\(Color.red) " .blue"#\n'), [])
        self.assertEqual(kinds('// .red\n\nText("\\(Text("a.b(").foregroundStyle(.red)) .blue")\nColor.pink'), [(3, "stock color"), (4, "stock color")])
        self.assertEqual(kinds('let u = "http://x"; let c = Color.red // .blue'), [(1, "stock color")])

    def test_contextual_initializers_and_regex_literals(self):
        for swift in ('func tint() -> Color { .init("Brand") }', 'var fill: Color { return .init("Brand") }'):
            self.assertEqual([k for _, k in kinds(swift)], ["color literal"])
        for regex in (r'#/\.blue/#', r'##/\.blue/##', r'/\.blue/', '#/\n .blue\n/#'):
            self.assertEqual(kinds('let matcher = ' + regex + '\nColor.red'), [(2 + regex.count('\n'), "stock color")])
        self.assertEqual(kinds('let s: String = .init("Blue")'), [])
        self.assertEqual(kinds('let x = a / b // division\nColor.red'), [(2, "stock color")])

    def test_a_failure_names_the_place_and_exits_1(self):
        with tempfile.TemporaryDirectory() as d:
            f = pathlib.Path(d).resolve() / "View.swift"
            f.write_text("import SwiftUI\nlet c = Color.purple\n")
            with contextlib.redirect_stderr(io.StringIO()) as err:
                self.assertEqual(palette_check.main([str(f)]), 1)
            self.assertIn(f"{f}:2: stock color `Color.purple`; use a meaning from Mac/Sources/Theme.swift", err.getvalue())
            self.assertIn("palette_check: 1 color outside the palette", err.getvalue())
            f.write_text("let c = Theme.working\n")
            self.assertEqual(palette_check.main([str(f)]), 0)


if __name__ == "__main__":
    unittest.main()
