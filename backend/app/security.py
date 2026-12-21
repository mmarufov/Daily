"""Expose Daily session authentication to the generated Swift client."""
from __future__ import annotations

from fastapi import Depends, HTTPException
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer


bearer_scheme = HTTPBearer(
    auto_error=False,
    scheme_name="HTTPBearer",
    description="Daily session token returned by the sign-in endpoint.",
)


async def require_bearer_token(
    credentials: HTTPAuthorizationCredentials | None = Depends(bearer_scheme),
) -> str:
    """Return the bearer token, or raise the same 401 `_require_auth` raises."""
    if credentials is None or not credentials.credentials.strip():
        raise HTTPException(status_code=401, detail="Missing token")
    return credentials.credentials.strip()
