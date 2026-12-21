"""Signed fixtures exercise real PyJWT decoding with an offline key source."""
import asyncio
from pathlib import Path
import plistlib
import time
from types import SimpleNamespace

import jwt
from cryptography.hazmat.primitives.asymmetric import rsa
import pytest

from app import oauth


@pytest.fixture(scope="module")
def key():
    return rsa.generate_private_key(public_exponent=65537, key_size=2048)


@pytest.fixture(params=["google", "apple"])
def provider(request, monkeypatch, key):
    name = request.param
    monkeypatch.delenv(f"{name.upper()}_CLIENT_ID", raising=False)
    monkeypatch.setattr(oauth, "_key_client", lambda p: SimpleNamespace(
        get_signing_key_from_jwt=lambda token: SimpleNamespace(key=key.public_key())
    ))
    google = name == "google"
    claims = {
        "iss": "https://accounts.google.com" if google else "https://appleid.apple.com",
        "aud": oauth.GOOGLE_CLIENT_ID if google else oauth.APPLE_CLIENT_ID,
        "exp": int(time.time()) + 120,
        "sub": "reader",
        "email": "reader@example.org",
    }
    verify = oauth.verify_google_id_token if google else oauth.verify_apple_identity_token
    return verify, claims


def test_native_clients_match_defaults():
    root = Path(__file__).resolve().parents[2]
    plist = plistlib.loads((root / "Daily/GoogleService-Info.plist").read_bytes())
    assert oauth.GOOGLE_CLIENT_ID == plist["CLIENT_ID"]
    project = (root / "Daily.xcodeproj/project.pbxproj").read_text()
    assert f"PRODUCT_BUNDLE_IDENTIFIER = {oauth.APPLE_CLIENT_ID};" in project


@pytest.mark.parametrize("verified", [True, "true", False, "false", None])
def test_email_is_optional_and_requires_verification(provider, key, verified):
    verify, claims = provider
    token = jwt.encode(dict(claims, email_verified=verified), key, algorithm="RS256")
    result = asyncio.run(verify(token))
    assert result["provider_user_id"] == "reader"
    assert result["email"] == (claims["email"] if verified in (True, "true") else None)


@pytest.mark.parametrize("invalid", [
    {"iss": "other"}, {"aud": "other"}, {"exp": 1}, {"sub": " "}, {"sub": 5},
    {"exp": None}, {"iss": None}, {"aud": None}, {"sub": None},
])
def test_rejects_wrong_or_missing_claims(provider, key, invalid):
    verify, claims = provider
    claims.update(invalid)
    token = jwt.encode({k: v for k, v in claims.items() if v is not None}, key, algorithm="RS256")
    with pytest.raises(oauth.HTTPException) as error:
        asyncio.run(verify(token))
    assert error.value.status_code == 401


def test_key_service_unavailable_is_retryable(provider, monkeypatch):
    verify, _ = provider

    def unavailable(provider):
        raise jwt.PyJWKClientConnectionError("offline")

    monkeypatch.setattr(oauth, "_key_client", unavailable)
    with pytest.raises(oauth.HTTPException) as error:
        asyncio.run(verify("opaque"))
    assert error.value.status_code == 503
