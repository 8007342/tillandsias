# @trace order:3097-amdi
"""Refuses every workflow that makes a picture or a video, in a studio that has no graphics card.

The tray mounts this file as a ComfyUI custom node only when it starts the studio with --cpu, for sound (operator ruling
2026-12-27: pictures are never rendered on the CPU). It sees every way in: the window, the MCP tools and a direct call.
"""
from aiohttp import web

import nodes
from server import PromptServer

NODE_CLASS_MAPPINGS = {}
SOUND = ("SaveAudio", "PreviewAudio", "Tillandsias")          # the output nodes that are allowed; the last is our own audio pack


def picture_output(prompt):
    """The class of the first output node that does not make sound, or None. A picture of a sound (TillandsiasAudioScope) is sound."""
    for node in prompt.values():
        cls = node.get("class_type", "")
        if cls.startswith(SOUND) or not getattr(nodes.NODE_CLASS_MAPPINGS.get(cls), "OUTPUT_NODE", False):
            continue
        links = [v for v in node.get("inputs", {}).values() if isinstance(v, list) and len(v) == 2]
        if links and all(prompt.get(str(v[0]), {}).get("class_type") == "TillandsiasAudioScope" for v in links):
            continue
        return cls
    return None


@web.middleware
async def guard(request, handler):
    if request.method == "POST" and request.path.rstrip("/").endswith("/prompt"):
        try:
            cls = picture_output((await request.json()).get("prompt") or {})
        except Exception:                                    # not a workflow at all: ComfyUI answers it, or this refuses it
            cls = "an unreadable workflow"
        if cls:
            why = f"gpu_required: this studio has no graphics card, so it makes sound only; {cls} would render on the CPU"
            return web.json_response({"error": {"type": "gpu_required", "message": why, "details": why, "extra_info": {}}, "node_errors": {}}, status=400)
    return await handler(request)


PromptServer.instance.app.middlewares.append(guard)
print("[tillandsias] sound-only studio: workflows that make pictures are refused (gpu_required)")
