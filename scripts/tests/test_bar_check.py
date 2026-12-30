"""scripts/bar_check.py: a chart bar without the shared corners fails, and marks that aren't bars pass."""
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent))
import bar_check  # noqa: E402


def lines(swift):
    return [n for n, _ in bar_check.findings(swift)]


class BarCheck(unittest.TestCase):
    def test_the_real_sources_pass(self):
        self.assertEqual(bar_check.check(bar_check.DEFAULT), [])

    def test_a_square_bar_fails(self):
        self.assertEqual(lines('BarMark(x: .value("a", f(1)), y: .value("b", 2))\n    .foregroundStyle(c(1))\nText("x").barCorners()'), [1])
        self.assertEqual(lines('\nRectangleMark(xStart: a, xEnd: b,\n    yStart: .value("b", 0), yEnd: c)\n    .foregroundStyle(d)'), [2])

    def test_a_radius_of_its_own_fails(self):
        self.assertEqual(lines('BarMark(x: a, y: b)\n    .barCorners()\n    .cornerRadius(3)'), [3])

    def test_a_view_that_is_not_a_bar_keeps_its_radius(self):
        self.assertEqual(lines('Image("a").cornerRadius(8)'), [])

    def test_modifiers_after_a_trailing_closure_count(self):
        self.assertEqual(lines('BarMark(x: a, y: b)\n    .annotation(position: .top) { Text("(") }\n    .barCorners()'), [])
        self.assertEqual(lines('BarMark(x: a, y: b)\n    .annotation { Text("a") } other: { c }\n    .barCorners()'), [])
        self.assertEqual(lines('BarMark(x: a, y: b).annotation(position: .top) { Text("a").barCorners() }'), [1])
        self.assertEqual(lines('BarMark(x: a, y: b).barCorners()\n    .annotation { c }\n    .cornerRadius(2)'), [3])

    def test_a_canvas_bar_with_a_radius_of_its_own_fails(self):
        self.assertEqual(lines('c.fill(Path(roundedRect: CGRect(x: 0, y: f(1)),\n    cornerRadius: 1), with: d)'), [1])
        self.assertEqual(lines('c.fill(Path(roundedRect: r, cornerRadius: 1), with: d)  // Not a bar: a stripe'), [])
        self.assertEqual(lines('c.fill(Path(roundedRect: r, cornerRadius: radius), with: d)'), [1])
        self.assertEqual(lines('Path(roundedRect: rect, cornerRadius: Self.corner(2))'), [])

    def test_a_square_canvas_bar_fails(self):
        self.assertEqual(lines('c.fill(Path(CGRect(x: 0, y: 1, width: 2, height: 3)), with: d)'), [1])
        self.assertEqual(lines('c.fill(Path(CGRect(x: 0, y: 1, width: 2, height: 3)), with: d)  // Not a bar: a band'), [])
        self.assertEqual(lines('c.clip(to: Path(CGRect(x: 0, y: 1, width: 2, height: 3)))\nc.fill(BarShape().path(in: r), with: d)'), [])

    def test_a_label_that_quotes_the_exemption_is_not_one(self):
        self.assertEqual(lines('BarMark(x: .value("// Not a bar: x", a), y: b)'), [1])

    def test_shared_corners_pass_anywhere_in_the_modifiers(self):
        self.assertEqual(lines('BarMark(x: a, y: b)\n    .foregroundStyle(by: .value("(", c))\n    // why\n    .barCorners()\n    .opacity(1)'), [])

    def test_marks_that_are_not_bars_pass(self):
        self.assertEqual(lines('RectangleMark(x: a, y: b, height: 1).foregroundStyle(c)'), [])
        self.assertEqual(lines('RectangleMark(x: a, yStart: b, yEnd: c)  // Not a bar: a stripe\n    .foregroundStyle(d)'), [])
        self.assertEqual(lines('RectangleMark(x: a, yStart: b, yEnd: c)  // Not a bar:\n    .foregroundStyle(d)'), [1])


if __name__ == "__main__":
    unittest.main()
