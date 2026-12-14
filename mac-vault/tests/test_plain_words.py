"""No screen writes jargon: every Chinese sentence in the App's source is checked."""
import re
import unittest
from pathlib import Path

APP = Path(__file__).resolve().parents[2] / "ios-vault/Vault"
JARGON = ("首字", "token", "429", "413", "限流", "上游", "probe", "模型 ID", "模型ID")


def sentences():
    files = sorted((APP / "UI").glob("*.swift")) + [APP / "Core" / n for n in
                                                     ("Logic.swift", "AppModel.swift", "Service.swift", "Models.swift", "Local.swift")]
    for path in files:
        source = path.read_text()
        if path.name == "Logic.swift":  # the translation table itself has to name what it replaces
            start = source.index("private static let words")
            source = source[:start] + source[source.index("\n    ]", start):]
            # The words matched against what sites answer are never shown.
            start = source.index("enum ReadVerdict")
            source = source[:start] + source[source.index("\n    static func said", start):]
        for line in source.splitlines():
            line = line.split("//")[0] if not line.strip().startswith('"') else line
            for text in re.findall(r'"((?:[^"\\]|\\.)*)"', line):
                words = re.sub(r"\\\([^)]*\)", "", text)  # interpolated code is not shown as written
                words = re.sub(r'max_(?:output_)?tokens|\["length","max_tokens"\]', "", words)  # copied code, not prose
                if re.search(r"[一-鿿]", words):
                    yield path.name, words


class PlainWords(unittest.TestCase):
    def test_no_jargon_on_any_screen(self):
        found = [(name, text) for name, text in sentences() if any(j in text for j in JARGON)]
        self.assertEqual(found, [])
        self.assertGreater(len(list(sentences())), 200)

    def test_home_shows_no_numbers_of_the_trade(self):
        dashboard = (APP / "UI/Dashboard.swift").read_text()
        home = dashboard[dashboard.index("struct HomeView"):dashboard.index("enum LightColor")]
        self.assertIn("official: true", home)
        for forbidden in ("maskedKey", "HomeBoard.seconds", "model?.name", "bestModel", "Steady.line"):
            self.assertNotIn(forbidden, home)


if __name__ == "__main__":
    unittest.main()
