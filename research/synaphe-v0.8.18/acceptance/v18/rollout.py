"""Diagnostic-only full images. Neither observer participates in a decision."""
from contextlib import closing
import json
import sqlite3

from lab18 import call, dbrows, handoff, legacy, owner, packet, provider, rx
from recovery import attempt, compare


def normalized(raw):
    image = json.loads(raw)
    return {(rel,str(item[key])):item for rel,key,group in
            zip(("account","exposure","decision"),("id","op","business"),image)
            for item in group or []}


def observe(ledger):
    provider("""CREATE TABLE public.images(seq bigint GENERATED ALWAYS AS IDENTITY, attempt text, image text);
       CREATE FUNCTION public.observe() RETURNS trigger LANGUAGE plpgsql AS $$
       BEGIN
         INSERT INTO public.images(attempt,image) SELECT NEW.attempt,"""+handoff.IMAGE+"""::text;
         RETURN NULL;
       END $$;
       CREATE TRIGGER observe AFTER INSERT ON effect_owner.operation_receipt
       FOR EACH ROW EXECUTE FUNCTION public.observe()""")
    with closing(sqlite3.connect(ledger)) as db:
        db.executescript("""
          CREATE TABLE audit(attempt TEXT PRIMARY KEY, proposal TEXT, prior TEXT, confirmed TEXT);
          CREATE TRIGGER proposed AFTER INSERT ON pending BEGIN
            INSERT INTO audit SELECT NEW.attempt,NEW.proof,base,NULL FROM evidence;
          END;
          CREATE TRIGGER confirmed AFTER DELETE ON pending BEGIN
            UPDATE audit SET confirmed=(SELECT base FROM evidence) WHERE attempt=OLD.attempt;
          END;
        """)


def trail(family, verb, prior):
    with owner(prior=prior) as (host, ledger, _, _), rx.cluster():
        rx.create("workflow")
        if not prior:
            observe(ledger)
        binary = rx.binary
        try:
            if prior:
                rx.binary = legacy
            rx.kill(host, ["die",family,"before"], "before")
            body = packet(host,family)
            assert call(host,"lookup-owner",packet=body) == "PENDING"
            attempt(host,body,verb,rx.binary)
            answer = call(host,"lookup-owner",packet=body)
            assert answer != "PENDING" and call(host,"receiver",verb,"ok",packet=body) == answer
            assert call(host,"lookup-owner",packet=body) == answer
            if prior:
                # The actual v17 receiver persisted each proposed full image.
                images = [provider("SELECT image FROM effect_owner.operation_receipt WHERE attempt="+
                                   handoff.literal(key)) for key, in dbrows("SELECT attempt FROM resolutions ORDER BY rowid")]
            else:
                images = []
                compare()
                history = dbrows("SELECT * FROM audit ORDER BY rowid")
                assert len(history) == int(provider("SELECT count(*) FROM public.images"))
                for i,(aid, proof, before, after) in enumerate(history,1):
                    array = provider("SELECT image FROM public.images WHERE seq="+str(i)+" AND attempt="+handoff.literal(aid))
                    def expand(base):
                        return {(r,k):json.loads(v) for r,k,v in json.loads(base)[3]}
                    expected = expand(before)
                    if images:
                        assert expected == normalized(images[-1])
                    for r,k,x,y in json.loads(proof)[9]:
                        assert expected.pop((r,k),None) == (json.loads(x) if x else None)
                        if y:
                            expected[r,k] = json.loads(y)
                    assert expected == normalized(array) == expand(after)
                    images.append(array)
            return body, answer, images
        finally:
            rx.binary = binary


if __name__ == "__main__":
    for case in (("fx","finish"), ("ai","tool"), ("ai","settle")):
        old = trail(*case, True)
        new = trail(*case, False)
        assert old == new and len(new[2]) == (7 if case[0]=="fx" else 2)
        print("PASS original v17 ordered images, exact packet, all proposals and confirmations", case[1], len(new[2]))
