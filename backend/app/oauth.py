"""Verify provider ID tokens before opening a Daily session."""
import asyncio
from functools import lru_cache
import os

import jwt
from fastapi import HTTPException

# Public native client identifiers match the shipping iOS target.
GOOGLE_CLIENT_ID = "699054064041-ldo2rtg4cmchh28bih6vdll93f8ca4uk.apps.googleusercontent.com"
APPLE_CLIENT_ID = "com.Muhammad.Daily"
_KEYS = {
    "google": "https://www.googleapis.com/oauth2/v3/certs",
    "apple": "https://appleid.apple.com/auth/keys",
}
_ISSUERS = {
    "google": ["https://accounts.google.com", "accounts.google.com"],
    "apple": ["https://appleid.apple.com"],
}


@lru_cache(maxsize=2)
def _key_client(provider: str):
    return jwt.PyJWKClient(_KEYS[provider], timeout=5)


def _verify(provider: str, token: str, audience: str) -> dict:
    if not audience.strip():
        raise HTTPException(503, "Sign-in is not configured")
    try:
        key = _key_client(provider).get_signing_key_from_jwt(token)
        claims = jwt.decode(
            token, key=key.key, algorithms=["RS256"], audience=audience,
            issuer=_ISSUERS[provider],
            options={"require": ["exp", "iss", "aud", "sub"], "strict_aud": True},
        )
    except (jwt.PyJWKClientConnectionError, OSError) as exc:
        raise HTTPException(503, "Sign-in temporarily unavailable") from exc
    except (jwt.PyJWTError, TypeError, ValueError, OverflowError) as exc:
        raise HTTPException(401, "Invalid identity token") from exc

    subject = claims["sub"]
    if not isinstance(subject, str) or not subject.strip():
        raise HTTPException(401, "Invalid identity token")
    verified = claims.get("email_verified")
    return {
        "provider": provider,
        "provider_user_id": subject,
        "email": claims.get("email") if verified is True or verified == "true" else None,
        "name": claims.get("name"),
        "picture": claims.get("picture"),
        "raw": claims,
    }


async def verify_google_id_token(token: str) -> dict:
    audience = os.getenv("GOOGLE_CLIENT_ID", GOOGLE_CLIENT_ID)
    return await asyncio.to_thread(_verify, "google", token, audience)


async def verify_apple_identity_token(token: str) -> dict:
    audience = os.getenv("APPLE_CLIENT_ID", APPLE_CLIENT_ID)
    return await asyncio.to_thread(_verify, "apple", token, audience)
