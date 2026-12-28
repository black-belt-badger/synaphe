"""Pin and launch a Linux shadow diagnostic with compiled workflow and codecs."""
import argparse
import hashlib
import os
from pathlib import Path

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action",choices=("pin","run"))
    parser.add_argument("record",type=Path)
    parser.add_argument("executable",type=Path)
    parser.add_argument("configuration",type=Path)
    parser.add_argument("arguments",nargs="*")
    args=parser.parse_args()
    configuration=args.configuration.read_bytes()
    with args.executable.open("rb") as binary:
        digest=hashlib.sha256(b"Synaphe shadow deployment v16\0"+
            hashlib.file_digest(binary,"sha256").digest()+hashlib.sha256(configuration).digest()).hexdigest()
        if args.action=="pin":
            with args.record.open("x") as record:
                record.write(digest+"\n")
            return
        if args.record.read_text()!=digest+"\n":
            raise SystemExit("Deployment differs from retained record")
        os.execve(binary.fileno(),[str(args.executable),*args.arguments],
            dict(os.environ,SYNAPHE_SHADOW_DEPLOYMENT=digest,SYNAPHE_SHADOW_CONFIGURATION=configuration.decode("utf8")))

if __name__=="__main__":
    main()
