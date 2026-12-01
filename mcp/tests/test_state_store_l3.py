"""The state store on a Postgres L3 by configuration (TRS-25, chunk 21): the same collections
as on the SQLite file, the Postgres tables made from the same schemas when missing.

What a unit run can hold without a database: which L3 the server's configuration picks, the
DDL each table gets, that only missing tables are made, and that the store's whole surface
behaves the same over 3tears' L3-by-URL path as over the default file (the path a Postgres
store takes, run here on a sqlite:/// URL). The same surface on a real Postgres runs when
AIDC_TEST_POSTGRES_URL names one of its own (marked `postgres`, skipped otherwise); the live
check runs it on the cluster's."""
import os
import uuid
from typing import Any

import pytest

from aidc_mcp import store
from tests.statefiles import dead_letters

# --- which L3 ---------------------------------------------------------------------------------

def test_the_sqlite_file_in_the_state_dir_is_the_default():
    assert store.l3_url({}) is None


def test_a_postgres_dsn_picks_the_postgres_l3(tmp_path):
    # prawduct:allow prawduct/credential-shape -- a made-up test fixture, not a credential
    dsn = "postgresql://aidc:secret@db.example:5432/aidc_alice"
    assert store.l3_url({store.L3_URL_ENV: dsn}) == dsn
    url_file = tmp_path / "url"
    url_file.write_text(dsn + "\n", encoding="utf-8")
    # a DSN carries a password: the server is given it as a file
    assert store.l3_url({store.L3_URL_FILE_ENV: str(url_file)}) == dsn


@pytest.mark.parametrize("env", [
    {store.L3_URL_ENV: "mysql://x/y"},
    {store.L3_URL_ENV: "sqlite:///elsewhere.sqlite"},
    {store.L3_URL_FILE_ENV: "/nonexistent/aidc-l3-url"},
])
def test_an_l3_the_store_cannot_use_stops_it_at_start(env):
    with pytest.raises(store.StoreError):
        store.l3_url(env)


# --- the Postgres tables -------------------------------------------------------------------------

def test_every_table_has_its_postgres_ddl_from_the_same_schema():
    ddl = store.postgres_tables_ddl()
    assert set(ddl) == set(store.TABLES)
    for name, statements in ddl.items():
        assert statements[0].strip().startswith(f"CREATE TABLE {name} ("), name
    # the ledger's index, which every delivery pass reads through, is made with it
    assert any(s.startswith(f"CREATE UNIQUE INDEX {store.LEDGER_INDEX} ON deliveries")
               for s in ddl["deliveries"])
    assert "document JSONB" in ddl["dead_letters"][0] and "id UUID" in ddl["dead_letters"][0]


class FakePostgres:
    """The surface ensure_postgres_tables uses: which tables exist, and a transaction's
    connection that records what it runs."""

    def __init__(self, existing: set[str]):
        self.existing = existing
        self.ran: list[tuple[int, str]] = []
        self._tx = 0

    async def fetchval(self, query: str, *params: Any) -> Any:
        assert "to_regclass" in query
        return params[0] in self.existing

    def transaction(self):
        fake = self

        class Tx:
            async def __aenter__(self_inner):
                fake._tx += 1
                n = fake._tx

                class Conn:
                    async def execute(self_c, statement):
                        fake.ran.append((n, statement))
                return Conn()

            async def __aexit__(self_inner, *a):
                return None
        return Tx()


async def test_only_the_missing_tables_are_made_each_with_its_indexes_in_one_transaction():
    db = FakePostgres(existing={"watermarks", "send_queues", "deliveries"})
    made = await store.ensure_postgres_tables(db)
    assert set(made) == set(store.TABLES) - {"watermarks", "send_queues", "deliveries"}
    assert not any("CREATE TABLE deliveries" in s or "CREATE TABLE watermarks" in s
                   for _n, s in db.ran)
    # each table's statements in a transaction of their own
    by_tx: dict[int, list[str]] = {}
    for n, s in db.ran:
        by_tx.setdefault(n, []).append(s)
    assert len(by_tx) == len(made)
    again = FakePostgres(existing=set(store.TABLES))
    assert await store.ensure_postgres_tables(again) == [] and again.ran == []


# --- the same surface over either L3 --------------------------------------------------------------

def _exercise(st: store.StateStore) -> None:
    """The store's surface, each part read back: documents, rows by column, the ledger,
    dead letters."""
    st.put("watermarks", store.key_of("s", "c"), {"mark": 1}, session="s", conversation_id="c")
    st.put("watermarks", store.key_of("s", "c"), {"mark": 2}, session="s", conversation_id="c")
    st.put("watermarks", store.key_of("s", "d"), {"mark": 3}, session="s", conversation_id="d")
    assert st.get("watermarks", store.key_of("s", "c")) == {"mark": 2}
    assert [r.document for r in st.rows("watermarks", conversation_id="d")] == [{"mark": 3}]
    st.delete("watermarks", store.key_of("s", "d"))
    assert st.get("watermarks", store.key_of("s", "d")) is None
    st.ledger_add("s", "c", "fp1")
    st.ledger_add("s", "c", "fp1")
    st.ledger_add("s", "c", "mesh:fp1")
    st.ledger_add("s", "other", "fp2")
    assert st.ledger("s", "c") == {"fp1", "mesh:fp1"}
    st.add_dead_letter("reply", "s", "c", "undelivered:mesh", {"delivery_id": "d-1"})
    assert [d["document"] for d in st.dead_letters(reason="undelivered:mesh")] == [
        {"delivery_id": "d-1"}]


def test_the_default_file_store_does_all_of_it(tmp_path):
    _exercise(store.for_dir(tmp_path / "state"))


def test_the_l3_by_url_path_a_postgres_store_takes_does_the_same(tmp_path):
    base = tmp_path / "state"
    st = store.StateStore(base, f"sqlite:///{base}/by-url.sqlite")
    store._run(st._open)
    try:
        _exercise(st)
    finally:
        store._run(st._close)
    assert (base / "by-url.sqlite").exists()


@pytest.mark.postgres
def test_a_postgres_store_does_the_same_and_keeps_it_across_a_reopen(tmp_path):
    dsn = os.environ.get("AIDC_TEST_POSTGRES_URL", "")
    if not dsn:
        pytest.skip("AIDC_TEST_POSTGRES_URL names no Postgres of the test's own")
    base = tmp_path / "state"
    st = store.StateStore(base, dsn)
    store._run(st._open)
    marker = uuid.uuid4().hex
    try:
        _exercise(st)
        st.put("markers", store.key_of(marker, "k"), {"m": marker}, session=marker, kind="k")
    finally:
        store._run(st._close)
    again = store.StateStore(base, dsn)
    store._run(again._open)
    try:
        assert again.get("markers", store.key_of(marker, "k")) == {"m": marker}
    finally:
        again.delete("markers", store.key_of(marker, "k"))
        store._run(again._close)


def test_the_server_opens_its_store_where_its_configuration_says(tmp_path, monkeypatch):
    seen = []

    async def fake_open(self):
        seen.append(self.url)
    monkeypatch.setattr(store.StateStore, "_open", fake_open)
    monkeypatch.setenv(store.L3_URL_ENV, "postgresql://aidc@db.example/aidc_alice")
    store.for_dir(tmp_path / "pg-state")
    monkeypatch.delenv(store.L3_URL_ENV)
    store.for_dir(tmp_path / "file-state")
    assert seen == ["postgresql://aidc@db.example/aidc_alice", None]
    store._stores.pop((tmp_path / "pg-state").resolve(), None)
    store._stores.pop((tmp_path / "file-state").resolve(), None)


def test_dead_letters_helper_still_reads_the_file_store(tmp_path):
    st = store.for_dir(tmp_path / "s")
    st.add_dead_letter("reply", "s", "c", "undelivered", {"x": 1})
    assert dead_letters(tmp_path / "s") == [{"x": 1}]
