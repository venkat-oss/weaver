# SPDX-License-Identifier: Apache-2.0

from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

import assemble as a


class AssemblyTest(unittest.TestCase):
    def setUp(self):
        work = TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.version = "0.29.0"
        self.inputs = self.root / "inputs"
        self.inputs.mkdir()
        self.output = self.root / "output"
        self.archives = [
            (kind, self.put(name, f"test artifact for {kind}"))
            for kind, name in a.ARCHIVES.items()
        ]
        code = [f'APP_VERSION="{self.version}"', 'case "$_artifact_name" in']
        for kind, path in self.archives:
            code.extend([
                f'    "{path.name}")', f'        _arch="{kind}"',
                f'        _zip_ext="{".zip" if kind == a.WINDOWS else ".tar.xz"}"',
                '        _checksum_style="sha256"',
                f'        _checksum_value="{a.sha(path)}"', "        ;;",
            ])
        self.shell = self.put(a.INSTALLERS["shell"], "\n".join([*code, "esac", ""]))
        ps = self.put(a.INSTALLERS["powershell"], f"$app_version = '{self.version}'\n"
                      f'      "artifact_name" = "{a.ARCHIVES[a.WINDOWS]}"\n')
        self.installers = [("shell", self.shell), ("powershell", ps), ("msi", self.put(a.INSTALLERS["msi"], "msi"))]
        self.source = self.put(a.SOURCE, "source")

    def put(self, name, content):
        path = self.inputs / name
        path.write_text(content, encoding="utf-8")
        return path

    def run_assembly(self, **overrides):
        a.assemble(**{
            "output": self.output, "version": self.version, "archives": self.archives,
            "installers": self.installers, "source": self.source, **overrides,
        })

    def test_layout_and_order_independence(self):
        self.run_assembly()
        replay = self.root / "replay"
        self.run_assembly(output=replay, archives=self.archives[::-1], installers=self.installers[::-1])
        self.assertEqual(a.verify_tree(self.output), self.version)
        self.assertEqual(len(list(self.output.iterdir())), 22)
        for f in self.output.iterdir():
            other = replay / f.name
            self.assertEqual(f.read_bytes(), other.read_bytes())
            self.assertEqual(f.stat().st_mtime, 0)
        lines = (self.output / a.SUMS).read_text().splitlines()
        names = [line.split(" *")[1] for line in lines if line]
        self.assertEqual(names, sorted({*a.ARCHIVES.values(), a.SOURCE, a.INSTALLERS["msi"]}))
        self.assertEqual(lines[-1], "")
        self.assertEqual((self.output / a.INSTALLERS["shell"]).read_bytes(), self.shell.read_bytes())
        a_file = self.output / a.ARCHIVES[a.WINDOWS]
        a_file.write_text("tampered")
        with self.assertRaisesRegex(ValueError, "digests"):
            a.verify_tree(self.output)

    def test_duplicate_global_name_refused_without_output(self):
        second = self.root / "second-copy"
        second.mkdir()
        duplicate = second / self.shell.name
        duplicate.write_bytes(self.shell.read_bytes())
        with self.assertRaisesRegex(ValueError, "duplicate release input kind: shell"):
            self.run_assembly(installers=[*self.installers, ("shell", duplicate)])
        self.assertFalse(self.output.exists())

    def test_wrong_association_escape_and_incomplete_refused(self):
        target, path = self.archives[0]
        cases = [
            {"archives": [(target, self.archives[1][1]), *self.archives[1:]]},
            {"archives": [("../" + target, path), *self.archives[1:]]},
            {"archives": [(target, self.inputs / ".." / self.inputs.name / path.name), *self.archives[1:]]},
            {"archives": self.archives[:-1]},
            {"output": self.root / ".." / "outside"},
            {"installers": [("sha256.sum", self.shell), *self.installers[1:]]},
        ]
        for values in cases:
            with self.subTest(values=values), self.assertRaises(ValueError):
                self.run_assembly(**values)
            self.assertFalse(self.output.exists())

    def test_stale_shell_refused_without_output(self):
        self.archives[0][1].write_bytes(b"replacement")
        with self.assertRaisesRegex(ValueError, "installer archive digest does not match"):
            self.run_assembly()
        self.assertFalse(self.output.exists())

    def test_occupied_and_declared_empty_outputs(self):
        self.output.mkdir()
        with self.assertRaises(FileExistsError):
            self.run_assembly()
        self.run_assembly(allow_empty_tree=True)
        files = {p.name for p in self.output.iterdir()}
        with self.assertRaises(FileExistsError):
            self.run_assembly(allow_empty_tree=True)
        self.assertEqual({p.name for p in self.output.iterdir()}, files)


if __name__ == "__main__":
    unittest.main()
