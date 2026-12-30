"""Generates Resources/AppIcons/*.icon (Icon Composer bundles): the mascot gang over a terminal window and in a split-pane window.

Usage: python3 -I scripts/generate-icons.py
"""
import json
import math
import os
import shutil

ROOT = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "Resources", "AppIcons")
INK = "#2A1F1A"
TINTS = {"base": "#D97757", "light": "#E68C66", "deep": "#C6644A"}
PERSONA_TINT = {"cool": "base", "cute": "light", "grumpy": "deep"}


def svg(content, defs=""):
    return ('<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">'
            f'<defs>{defs}</defs>{content}</svg>\n')


def place(content, cx, cy, s, rot=0):
    # Mascot art is drawn centred on (512, 512); place() moves that centre to (cx, cy), rotates and scales it.
    return f'<g transform="translate({cx} {cy}) rotate({rot}) scale({s}) translate(-512 -512)">{content}</g>'


ARMS = {
    "side-l": '<rect x="214" y="440" width="110" height="96" rx="40"/>',
    "side-r": '<rect x="700" y="440" width="110" height="96" rx="40"/>',
    "wave-r": '<rect x="700" y="250" width="96" height="200" rx="46" transform="rotate(28 742 450)"/>',
    "point-l": '<rect x="150" y="470" width="190" height="90" rx="44" transform="rotate(-24 300 515)"/>',
}


def body(color, arms):
    shapes = ['<rect x="282" y="340" width="460" height="290" rx="78"/>'] + [ARMS[a] for a in arms]
    shapes += [f'<rect x="{x}" y="580" width="48" height="112" rx="22"/>' for x in (322, 420, 556, 654)]
    return f'<g fill="{color}">{"".join(shapes)}</g>'


def face(persona, gx=0, gy=0):
    if persona == "cute":
        out = ""
        for x in (404, 572):
            out += f'<rect x="{x + gx}" y="{410 + gy}" width="48" height="92" rx="24" fill="{INK}"/>'
            out += f'<circle cx="{x + 32 + gx}" cy="{432 + gy}" r="10" fill="#FFFFFF"/>'
        out += "".join(f'<ellipse cx="{x}" cy="530" rx="34" ry="18" fill="#F4A6A0" opacity="0.85"/>'
                       for x in (360, 664))
        return out
    if persona == "cool":
        return (f'<g transform="translate({gx * 0.6} {gy * 0.4})">'
                '<path d="M352 420 H672 V454 Q672 500 626 500 H578 Q540 500 532 466 H492 '
                'Q484 500 446 500 H398 Q352 500 352 454 Z" fill="#17171D"/>'
                '<path d="M380 438 L420 438 L398 470 Z" fill="#FFFFFF" opacity="0.7"/></g>'
                f'<path d="M478 566 Q522 578 560 550" fill="none" stroke="{INK}" stroke-width="16" '
                'stroke-linecap="round"/>')
    if persona == "grumpy":
        out = ""
        for x in (404, 572):
            out += f'<rect x="{x + gx}" y="{452 + gy * 0.3}" width="48" height="50" rx="22" fill="{INK}"/>'
            out += f'<rect x="{x - 10}" y="448" width="68" height="16" rx="8" fill="{INK}"/>'
        out += (f'<path d="M386 400 L458 424 M638 400 L566 424" stroke="{INK}" stroke-width="20" '
                'stroke-linecap="round"/>'
                f'<path d="M478 578 Q512 552 546 578" fill="none" stroke="{INK}" stroke-width="16" '
                'stroke-linecap="round"/>')
        return out
    raise ValueError(persona)


ACCESSORIES = {
    "grumpy": ('<path d="M300 356 C300 196 724 196 724 356 Z" fill="#F5C542"/>'
               '<rect x="254" y="330" width="516" height="48" rx="24" fill="#F5C542"/>'
               '<rect x="492" y="224" width="40" height="120" rx="20" fill="#E0A428"/>'),
    "cool": ('<path d="M290 480 C290 160 734 160 734 480" fill="none" stroke="#3A3F4B" stroke-width="36"/>'
             '<rect x="244" y="404" width="88" height="130" rx="38" fill="#3A3F4B"/>'
             '<rect x="692" y="404" width="88" height="130" rx="38" fill="#3A3F4B"/>'
             '<path d="M290 530 Q300 610 410 596" fill="none" stroke="#3A3F4B" stroke-width="22" '
             'stroke-linecap="round"/><circle cx="420" cy="594" r="24" fill="#3A3F4B"/>'),
    "cute": ('<path d="M650 330 L572 272 L572 388 Z M650 330 L728 272 L728 388 Z" fill="#EC5C8E" '
             'stroke="#EC5C8E" stroke-width="30" stroke-linejoin="round"/>'
             '<circle cx="650" cy="330" r="32" fill="#D94479"/>'),
}


def srgb(hexcol, a=1.0):
    r, g, b = (int(hexcol[i:i + 2], 16) / 255 for i in (1, 3, 5))
    return f"srgb:{r:.5f},{g:.5f},{b:.5f},{a:.5f}"


def gradient(top, bottom):
    return {"linear-gradient": [srgb(top), srgb(bottom)],
            "orientation": {"start": {"x": 0.5, "y": 0}, "stop": {"x": 0.5, "y": 0.75}}}


class Icon:
    """Collects SVG assets and groups (front to back) and writes an Icon Composer bundle."""

    def __init__(self, name, fill):
        self.name, self.fill, self.assets, self.groups = name, fill, {}, []

    def group(self, layers, translucency=None, blur=None, shadow=("layer-color", 0.5), specular=True):
        """layers: list (top to bottom) of (name, svg content, glass, defs, extra json)."""
        out = []
        for name, content, glass, defs, extra in layers:
            self.assets[name] = svg(content, defs)
            d = {"image-name": f"{name}.svg", "name": name, "glass": glass}
            d.update(extra)
            out.append(d)
        g = {"layers": out, "shadow": {"kind": shadow[0], "opacity": shadow[1]},
             "specular": specular, "lighting": "combined"}
        g["translucency"] = ({"enabled": True, "value": translucency} if translucency is not None
                             else {"enabled": False, "value": 0})
        if blur is not None:
            g["blur-material"] = blur
        self.groups.append(g)

    def write(self):
        path = os.path.join(ROOT, f"{self.name}.icon")
        shutil.rmtree(path, ignore_errors=True)
        os.makedirs(os.path.join(path, "Assets"))
        for fname, content in self.assets.items():
            with open(os.path.join(path, "Assets", f"{fname}.svg"), "w") as f:
                f.write(content)
        with open(os.path.join(path, "icon.json"), "w") as f:
            json.dump({"fill": self.fill, "groups": self.groups,
                       "supported-platforms": {"squares": ["macOS"]}}, f, indent=2)


def L(name, content, glass=True, defs="", **extra):
    return (name, content, glass, defs, extra)


def mascot_layers(name, persona, cx, cy, s, rot=0, gaze=(0, 0), arms=("side-l", "side-r"), clip=None):
    """Layers (accessory, face, body) for one gang member; clip is an (x, y, w, h, r) rectangle."""
    defs, wrap = "", (lambda c: c)
    if clip:
        x, y, w, h, r = clip
        defs = f'<clipPath id="c"><rect x="{x}" y="{y}" width="{w}" height="{h}" rx="{r}"/></clipPath>'
        wrap = lambda c: f'<g clip-path="url(#c)">{c}</g>'
    p = lambda c: wrap(place(c, cx, cy, s, rot))
    return [L(f"{name}-acc", p(ACCESSORIES[persona]), defs=defs),
            L(f"{name}-face", p(face(persona, *gaze)), glass=False, defs=defs),
            L(f"{name}-body", p(body(TINTS[PERSONA_TINT[persona]], arms)), defs=defs)]


# ---------- H: gang peeking over a tilted glass terminal window ----------

TILT = -3  # degrees, pivot at the centre of the top edge
EDGE_Y = 470


def edge_y(x):
    return EDGE_Y + (x - 512) * math.sin(math.radians(TILT))


def tilt(content):
    return f'<g transform="rotate({TILT} 512 {EDGE_Y})">{content}</g>'


def bar(x, y, w, color):
    return f'<rect x="{x}" y="{y}" width="{w}" height="24" rx="12" fill="{color}"/>'


def chevron(x, y, color):
    return (f'<path d="M{x} {y - 4} l22 16 l-22 16" fill="none" stroke="{color}" stroke-width="12" '
            'stroke-linecap="round" stroke-linejoin="round"/>')


def terminal_text():
    return '<g>' + (chevron(176, 596, "#5BE38A") + bar(216, 594, 230, "#E9EDF5") + bar(462, 594, 120, "#7FD3FF")
            + bar(176, 642, 300, "#8A93A8") + bar(492, 642, 150, "#F2A66B")
            + bar(176, 690, 190, "#B69CFF") + bar(382, 690, 210, "#5BE38A") + bar(608, 690, 90, "#8A93A8")
            + chevron(176, 750, "#5BE38A") + bar(216, 748, 150, "#E9EDF5")
            + '<rect x="380" y="736" width="30" height="50" rx="6" fill="#F5C542"/>') + '</g>'


def paw(x, persona, dy=0):
    return (f'<ellipse cx="{x}" cy="{edge_y(x) + dy}" rx="34" ry="24" '
            f'fill="{TINTS[PERSONA_TINT[persona]]}"/>')


def mug(x):
    y = edge_y(x) - 64
    return (f'<g transform="rotate({TILT} {x} {y + 64})">'
            f'<rect x="{x}" y="{y}" width="64" height="66" rx="12" fill="#F7F3EE"/>'
            f'<rect x="{x}" y="{y + 22}" width="64" height="16" fill="#D97757"/>'
            f'<path d="M{x + 62} {y + 16} q30 0 30 24 q0 24 -30 24" fill="none" stroke="#F7F3EE" '
            'stroke-width="12"/>'
            f'<path d="M{x + 20} {y - 12} q-12 -18 0 -36 M{x + 42} {y - 12} q-12 -18 0 -36" fill="none" '
            'stroke="#FFFFFF" stroke-width="9" stroke-linecap="round" opacity="0.8"/></g>')


def terminal_icon(name, fill, frame, screen, glow_color, glow_strength, halo=None, stars=False):
    icon = Icon(name, fill)
    # Front: paws hooked over the top edge, and the grumpy one's coffee.
    paws = (paw(150, "grumpy") + paw(262, "grumpy", -8) + paw(430, "cool") + paw(612, "cool")
            + paw(730, "cute"))
    icon.group([L("mug", mug(292)), L("paws", paws, glass=False)], shadow=("layer-color", 0.6))
    # Window: title-bar lights, text, glow, screen, frame, slab thickness.
    lights = "".join(f'<circle cx="{x}" cy="510" r="19" fill="{c}"/>'
                     for x, c in ((172, "#FF5F57"), (228, "#FEBC2E"), (284, "#28C840")))
    glow_defs = (f'<radialGradient id="g" cx="0.35" cy="0.55" r="0.75"><stop offset="0" stop-color="{glow_color}" '
                 f'stop-opacity="{glow_strength}"/><stop offset="1" stop-color="{glow_color}" stop-opacity="0"/>'
                 '</radialGradient>')
    icon.group([
        L("lights", tilt(lights)),
        L("text", tilt(terminal_text()), glass=False),
        L("glow", tilt('<rect x="146" y="552" width="732" height="320" rx="40" fill="url(#g)"/>'),
          glass=False, defs=glow_defs),
        L("screen", tilt(f'<rect x="146" y="552" width="732" height="320" rx="40" fill="{screen}"/>')),
        L("frame", tilt(f'<rect x="110" y="{EDGE_Y}" width="804" height="440" rx="72" fill="{frame}"/>')),
    ], translucency=0.35, blur=0.5, shadow=("neutral", 0.7))
    # Gang behind the window, from left: grumpy climbing, cool resting the chin, cute waving.
    icon.group(
        mascot_layers("grumpy", "grumpy", 212, 418, 0.42, rot=-10, gaze=(14, 6), arms=())
        + mascot_layers("cool", "cool", 522, 428, 0.50, gaze=(-10, 14), arms=())
        + mascot_layers("cute", "cute", 812, 432, 0.42, rot=6, gaze=(-16, 8), arms=("wave-r",)),
        shadow=("layer-color", 0.5))
    back = []
    if halo:
        back.append(L("halo", f'<ellipse cx="512" cy="660" rx="520" ry="380" fill="url(#h)"/>', glass=False,
                      defs=f'<radialGradient id="h"><stop offset="0" stop-color="{halo}" stop-opacity="0.55"/>'
                           f'<stop offset="1" stop-color="{halo}" stop-opacity="0"/></radialGradient>'))
    if stars:
        pts = ((150, 150, 6), (300, 90, 4), (420, 200, 5), (690, 120, 6), (860, 210, 4), (930, 90, 5),
               (90, 300, 4), (960, 330, 5))
        back.append(L("stars", "".join(f'<circle cx="{x}" cy="{y}" r="{r}" fill="#FFFFFF" opacity="0.8"/>'
                                         for x, y, r in pts), glass=False))
    if back:
        icon.group(back, shadow=("none", 0), specular=False)
    icon.write()


terminal_icon("terminal-day", gradient("#A8DBFF", "#3B6FD9"), frame="#FFFFFF", screen="#1A1F2E",
              glow_color="#7FD3FF", glow_strength=0.35)
terminal_icon("terminal-night", gradient("#1E2550", "#05060D"), frame="#5A6690", screen="#0B1020",
              glow_color="#5BE3B0", glow_strength=0.6, halo="#3FE0C0", stars=True)


# ---------- I: split-pane tiling window, one mascot per pane ----------

# Window frame as in round 3 (radius 96); panes are concentric with the frame: radius = frame radius - pane inset.
WIN = (104, 116, 816, 800, 96)
PANE_INSET = 36
PANE_R = WIN[4] - PANE_INSET
TL = (140, 214, 362, 316, PANE_R)
TR = (522, 214, 362, 316, PANE_R)
BOTTOM = (140, 550, 744, 330, PANE_R)
BL = (140, 550, 362, 330, PANE_R)
BR = (522, 550, 362, 330, PANE_R)


def rect(r, color):
    x, y, w, h, rx = r
    return f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="{rx}" fill="{color}"/>'


def split_icon(name, split_bottom):
    icon = Icon(name, gradient("#5867E0", "#1C2266"))
    # Unclipped; each mascot is anchored to its own pane (offsets from the pane origin) and pokes out
    # over the pane edges and dividers.
    def on(pane, dx, dy):
        return pane[0] + dx, pane[1] + dy

    gang = (mascot_layers("cool", "cool", *on(TL, 252, 238), 0.42, rot=8, gaze=(16, 10))
            + mascot_layers("cute", "cute", *on(TR, 82, 182), 0.40, rot=-12, gaze=(-18, 6)))
    if split_bottom:
        gang = mascot_layers("grumpy", "grumpy", *on(BL, 242, 192), 0.44, rot=10, gaze=(16, -10)) + gang
    else:
        gang = mascot_layers("grumpy", "grumpy", *on(BOTTOM, 330, 210), 0.46, gaze=(0, -14)) + gang
    icon.group(gang, shadow=("layer-color", 0.5))
    panes = [L("pane-tl", rect(TL, "#9CC4FF")), L("pane-tr", rect(TR, "#C6AEFF"))]
    if split_bottom:
        prompt = (f'<g transform="translate(600 650)">{chevron(0, 0, "#5BE38A").replace("stroke-width=\"12\"", "stroke-width=\"26\"").replace("l22 16 l-22 16", "l50 40 l-50 40")}'
                  '<rect x="78" y="70" width="90" height="26" rx="13" fill="#E9EDF5"/></g>'
                  + bar(570, 800, 200, "#8A93A8"))
        panes = [L("prompt", prompt, glass=False)] + panes + [L("pane-bl", rect(BL, "#8FE3D2")),
                                                              L("pane-br", rect(BR, "#1E2230"))]
    else:
        panes += [L("pane-b", rect(BOTTOM, "#8FE3D2"))]
    icon.group(panes, translucency=0.25, shadow=("neutral", 0.4))
    lights = "".join(f'<circle cx="{x}" cy="168" r="17" fill="{c}"/>'
                     for x, c in ((180, "#FF5F57"), (232, "#FEBC2E"), (284, "#28C840")))
    icon.group([L("lights", lights), L("window", rect(WIN, "#FFFFFF"))],
               translucency=0.5, blur=0.6, shadow=("neutral", 0.6))
    icon.write()


split_icon("split-quad", split_bottom=True)
