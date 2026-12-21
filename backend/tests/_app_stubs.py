"""Isolate provider access while using the installed HTTP and database libraries."""
import os
import sys
import types

# Import installed packages before older test modules try to stub them.
import bs4  # noqa: F401
import fastapi  # noqa: F401
import feedparser  # noqa: F401
import httpx  # noqa: F401
import jwt  # noqa: F401

# `app.main` builds a ChatService at import time, which constructs an
# OpenAIService, which refuses to exist without a key. Nothing in these tests
# makes a request; this only gets past the constructor.
os.environ.setdefault("OPENAI_API_KEY", "test-key-not-used")


def _stub(name: str, module) -> None:
    if name not in sys.modules:
        sys.modules[name] = module


class _FakeOpenAI:
    """Accepts the constructor kwargs the real client does; does nothing."""

    def __init__(self, *a, **kw):
        self.chat = types.SimpleNamespace(completions=types.SimpleNamespace(create=None))
        self.embeddings = types.SimpleNamespace(create=None)


_stub("openai", types.SimpleNamespace(OpenAI=_FakeOpenAI))
_stub("dotenv", types.SimpleNamespace(load_dotenv=lambda *a, **kw: None))

# Another test module may have registered a bare `OpenAI = object` stub first,
# which explodes on `OpenAI(api_key=...)`. Upgrade it, but never touch the real SDK.
_openai = sys.modules.get("openai")
if getattr(_openai, "OpenAI", None) is object:
    _openai.OpenAI = _FakeOpenAI

# `openai_service` does `from openai import OpenAI` at import time, so if it was
# already imported under a bare stub the name is bound there and fixing
# sys.modules alone is too late. Rebind it, then pre-seed the singleton so
# importing `app.main` (which constructs a ChatService at module scope) never
# runs the real constructor at all. Test modules stub `openai` in several
# different ways and import order varies, so this must not depend on who ran first.
# pytest can end up with the same file loaded under more than one module name
# (`app.services.openai_service` and `services.openai_service`), so patching a
# single instance is not enough — rebind the name everywhere it is bound to the
# bare `object` sentinel another test module installed.
for _name, _mod in list(sys.modules.items()):
    if _mod is not None and getattr(_mod, "OpenAI", None) is object:
        try:
            _mod.OpenAI = _FakeOpenAI
        except Exception:  # pragma: no cover - immutable module, nothing to do
            pass

try:
    import app.services.openai_service as _svc

    if getattr(_svc, "_openai_service", None) is None:
        _stub_service = _svc.OpenAIService.__new__(_svc.OpenAIService)
        _stub_service.client = _FakeOpenAI()
        _stub_service.model = "test-model"
        _stub_service.scoring_model = "test-model"
        _stub_service.keyed_scoring = False
        _svc._openai_service = _stub_service
except Exception as exc:  # pragma: no cover
    SEED_ERROR = exc

_stub("jose", types.SimpleNamespace(jwt=types.SimpleNamespace(decode=lambda *a, **kw: {})))
_stub("jose.jwt", sys.modules["jose"].jwt)
if "psycopg2" not in sys.modules:
    pg = types.ModuleType("psycopg2")
    pg.connect = lambda *a, **kw: None
    extras = types.ModuleType("psycopg2.extras")
    extras.RealDictCursor = object
    sys.modules["psycopg2"] = pg
    sys.modules["psycopg2.extras"] = extras

if "apscheduler" not in sys.modules:
    aps = types.ModuleType("apscheduler")
    sched = types.ModuleType("apscheduler.schedulers")
    aio = types.ModuleType("apscheduler.schedulers.asyncio")
    aio.AsyncIOScheduler = type("AsyncIOScheduler", (), {
        "__init__": lambda self, **kw: None,
        "add_job": lambda self, *a, **kw: None,
        "start": lambda self: None,
    })
    triggers = types.ModuleType("apscheduler.triggers")
    interval = types.ModuleType("apscheduler.triggers.interval")
    interval.IntervalTrigger = object
    sys.modules["apscheduler"] = aps
    sys.modules["apscheduler.schedulers"] = sched
    sys.modules["apscheduler.schedulers.asyncio"] = aio
    sys.modules["apscheduler.triggers"] = triggers
    sys.modules["apscheduler.triggers.interval"] = interval
