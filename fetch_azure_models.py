"""
Retrieve the list of Foundry Models "sold directly by Azure" from the
Microsoft Learn MCP server and emit the result as JSON.

Server:  https://learn.microsoft.com/api/mcp  (HTTP / streamable, public, no auth)
Tools used:
  - microsoft_docs_search : keyword search across Microsoft Learn
  - microsoft_docs_fetch  : fetch a full Learn page as markdown

Usage:
    pip install "mcp[cli]>=1.2"
    python fetch_azure_models.py            # prints JSON to stdout
    python fetch_azure_models.py models.json # also writes to file
"""

from __future__ import annotations

import asyncio
import json
import re
import sys
from typing import Any

from mcp import ClientSession
from mcp.client.streamable_http import streamablehttp_client

MCP_URL = "https://learn.microsoft.com/api/mcp"

# The two canonical Learn pages that define "Models sold by Azure".
DOC_URLS = [
    "https://learn.microsoft.com/en-us/azure/ai-foundry/foundry-models/concepts/models-sold-directly-by-azure?pivots=azure-openai",
    "https://learn.microsoft.com/en-us/azure/ai-foundry/foundry-models/concepts/models-sold-directly-by-azure?pivots=azure-direct-others",
]


def _text_from_tool_result(result: Any) -> str:
    """Concatenate all text blocks returned by an MCP tool call."""
    parts: list[str] = []
    for item in getattr(result, "content", []) or []:
        text = getattr(item, "text", None)
        if text:
            parts.append(text)
    return "\n".join(parts)


def _extract_model_ids(markdown: str) -> list[str]:
    """
    Pull likely model identifiers out of a Learn page's markdown.

    Heuristics (kept simple on purpose):
      - Backticked tokens that look like model IDs (gpt-*, o*-mini, sora*,
        text-embedding-*, FLUX*, Cohere-*, DeepSeek-*, Llama-*, MAI-*,
        Mistral-*, Kimi-*, grok-*, whisper, tts, etc.).
    """
    pattern = re.compile(
        r"`("
        r"gpt[-\w.]+|"
        r"o\d[-\w]*|"
        r"codex[-\w]*|"
        r"sora[-\w]*|"
        r"text-embedding[-\w]+|"
        r"computer-use[-\w]*|"
        r"whisper|tts(?:-hd)?|"
        r"FLUX[\w.\-\[\] ]+|"
        r"Cohere[-\w.]+|embed-v[-\w.]+|"
        r"DeepSeek[-\w.]+|"
        r"Llama[-\w.\-]+|"
        r"MAI-[\w.\-]+|model-router|"
        r"[Mm]istral[-\w.]+|"
        r"Kimi[-\w.\-]+|"
        r"grok[-\w.\-]+"
        r")`"
    )
    seen: dict[str, None] = {}
    for match in pattern.finditer(markdown):
        seen.setdefault(match.group(1), None)
    return list(seen.keys())


async def fetch_models() -> dict[str, Any]:
    async with streamablehttp_client(MCP_URL) as (read, write, _):
        async with ClientSession(read, write) as session:
            await session.initialize()

            # 1) Search Learn for the "models sold by Azure" article.
            search_result = await session.call_tool(
                "microsoft_docs_search",
                {"question": "Foundry Models sold directly by Azure list"},
            )

            # 2) Fetch the two pivot pages in full for the authoritative tables.
            pages: list[dict[str, Any]] = []
            for url in DOC_URLS:
                fetched = await session.call_tool(
                    "microsoft_docs_fetch", {"url": url}
                )
                markdown = _text_from_tool_result(fetched)
                pages.append(
                    {
                        "url": url,
                        "model_ids": _extract_model_ids(markdown),
                        "markdown": markdown,
                    }
                )

            return {
                "source": "Microsoft Learn MCP Server (microsoft_docs_*)",
                "mcp_endpoint": MCP_URL,
                "search_excerpt": _text_from_tool_result(search_result),
                "pages": pages,
            }


def main() -> None:
    result = asyncio.run(fetch_models())
    payload = json.dumps(result, indent=2, ensure_ascii=False)
    print(payload)
    if len(sys.argv) > 1:
        with open(sys.argv[1], "w", encoding="utf-8") as f:
            f.write(payload)


if __name__ == "__main__":
    main()
