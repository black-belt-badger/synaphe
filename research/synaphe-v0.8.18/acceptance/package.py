"""Append the v18 release to the pinned review, verifying all member contents."""
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tarfile
import tempfile
from zipfile import ZipFile, ZIP_DEFLATED

from check import digest

root = Path(__file__).resolve().parents[1]
parent = root.parent
baseline = "c96ada579a9ff80e4bdcf78c887e06d7ade8b115bb7302b5d40f4f9dca633b62"
output = parent/"Synaphe-v0.8.18.zip"
checksum = parent/(output.name+".sha256")
packages = {"synaphe":root, "synaphe-sqlite":root/"sqlite",
            "synaphe-postgresql":root/"postgresql","synaphe-driver-test":root/"driver-test"}


def members():
    files = []
    for path in root.rglob("*"):
        rel = path.relative_to(root)
        if {".build","__pycache__","dist-newstyle"}.intersection(rel.parts):
            continue
        assert not path.is_symlink(), rel
        if not path.is_file() or rel == Path("SHA256SUMS"):
            continue
        assert path.suffix not in (".sqlite",".pyc",".o",".hi",".db",".zip",".gz"), rel
        assert rel.name in (".gitignore","SDISTS") or path.suffix in (
            ".md",".project",".hs",".sh",".py",".yaml",".sql",".cabal",".log") or "golden" in rel.parts, rel
        files.append(path)
    return sorted(files)


def sources():
    archives = []
    for package, src in packages.items():
        name = package+"-0.8.18.0"
        path = parent/(name+".tar.gz")
        with tarfile.open(path) as archive:
            names = set()
            for item in archive:
                if item.isdir():
                    continue
                rel = Path(item.name).relative_to(name)
                assert item.isfile() and rel not in names and ".." not in rel.parts
                assert archive.extractfile(item).read() == (src/rel).read_bytes(), rel
                names.add(rel)
            assert Path(package+".cabal") in names
            assert {p.relative_to(src) for sub in ("src","test") for p in (src/sub).rglob("*.hs")} <= names
        archives.append(path)
    return sorted(archives)


def manifest(paths, base):
    return "".join(f"{digest(path)}  {path.relative_to(base)}\n" for path in paths)


def verify(prior, bundle, files):
    additions = {str(f.relative_to(parent)):f for f in files}
    with ZipFile(prior) as old, ZipFile(bundle) as current:
        names = current.namelist()
        assert len(names) == len(set(names)) == len(old.namelist())+len(additions)
        assert current.testzip() is None
        assert set(names) == set(old.namelist()) | set(additions)
        for name in old.namelist():
            assert current.read(name)==old.read(name), name
        for name, path in additions.items():
            assert current.read(name)==path.read_bytes(), name
        print("PASS",len(old.namelist()),"unchanged historical members,",len(additions),"verified additions")


def main():
    if not __debug__ or len(sys.argv) not in (2,3) or sys.argv[2:] not in ([],["--verify"]):
        raise SystemExit("python3 -B acceptance/package.py BASELINE.zip [--verify]")
    prior = Path(sys.argv[1]).resolve()
    assert digest(prior)==baseline
    index = root/"SHA256SUMS"
    sdists = root/"SDISTS"
    if sys.argv[2:]:
        assert index.read_text()==manifest(members(),root)
        archives = sources()
        assert sdists.read_text()==manifest(archives,parent)
        verify(prior,output,[index,*members(),*archives])
    else:
        for name in packages:
            shutil.copyfile(root/".build/sdist"/(name+"-0.8.18.0.tar.gz"),parent/(name+"-0.8.18.0.tar.gz"))
        archives = sources()
        sdists.write_text(manifest(archives,parent))
        paths = members()
        index.write_text(manifest(paths,root))
        files = [index,*paths,*archives]
        sp.run([sys.executable,"-B",root/"acceptance/check.py"],check=True)
        with tempfile.TemporaryDirectory(dir=root/".build") as tmp:
            bundle = Path(tmp)/output.name
            shutil.copyfile(prior,bundle)
            with ZipFile(bundle,"a",compression=ZIP_DEFLATED,compresslevel=9) as z:
                for path in files:
                    z.write(path,path.relative_to(parent))
            verify(prior,bundle,files)
            bundle.replace(output)
        checksum.write_text(manifest([output],parent))
    sp.run(["sha256sum","-c",checksum.name],cwd=parent,check=True)
    print(checksum.read_text().strip())


if __name__=="__main__":
    main()
