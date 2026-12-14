"""Builds the framed store screenshots and the feature graphic.

Picked raw screenshots from raw/<locale>/<n>.png are put into a phone frame on
an ember-glow background with a headline and a subline, and written to
fastlane/metadata/android/<locale>/images/phoneScreenshots/EN_1.png, EN_2.png,
... (DE_1.png, ... for de-DE).
F-Droid reads them from there, and the same files are uploaded to Google Play.
The 1024x500 feature graphic (Google Play only) goes to
fastlane/metadata/android/<locale>/images/featureGraphic.png.

Usage: python tools/store_screenshots/make.py
Needs Pillow and the Segoe UI fonts that ship with Windows.
"""

import random
from pathlib import Path

from PIL import Image, ImageDraw, ImageFilter, ImageFont, ImageStat

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
FONTS = Path("C:/Windows/Fonts")
ICON = ROOT / "fastlane/metadata/android/en-US/images/icon.png"

W, H = 1080, 1920  # 9:16, the size Google Play recommends
BG_TOP = (28, 18, 20)
BG_BOTTOM = (10, 10, 14)
EMBER = (255, 138, 31)
GLOW = (255, 98, 0)
TEXT = (250, 246, 242)
SUBTEXT = (214, 190, 172)

# Per output slide: (raw screenshot number, headline, subline). A "*part*" of
# the headline is drawn in the ember colour. No em-dashes in copy.
SLIDES = {
    "en-US": [
        (1, "Your LNbits, *in your pocket*", "Balance in sats and your currency at a glance"),
        (3, "Pay in *seconds*", "Scan, paste, tap NFC or pick a QR code image"),
        (4, "Get paid *your way*", "Lightning address, invoice or NFC"),
        (5, "Pay friends *by name*", "Contacts with Lightning addresses and LNURLs"),
        (6, "Share *your address*", "Lightning address, LNURL or BOLT12 as a QR code"),
        (8, "*Bolt Cards* built in", "Program, verify, disable or wipe NFC payment cards"),
    ],
    "de-DE": [
        (1, "Dein LNbits *für unterwegs*", "Guthaben in Sats und deiner Währung auf einen Blick"),
        (3, "Bezahlen in *Sekunden*", "Scannen, einfügen, NFC oder ein QR-Code-Bild"),
        (4, "Geld empfangen, *wie du willst*", "Lightning-Adresse, Rechnung oder NFC"),
        (5, "Freunde *per Name* bezahlen", "Kontakte mit Lightning-Adressen und LNURLs"),
        (6, "Teile *deine Adresse*", "Lightning-Adresse, LNURL oder BOLT12 als QR-Code"),
        (8, "*Bolt Cards* inklusive", "NFC-Bezahlkarten einrichten und verwalten"),
    ],
}

# Feature graphic: (tagline, line below it). No em-dashes in copy.
FEATURE = {
    "en-US": ("Your LNbits in your pocket", "Your server. Your sats. Open source."),
    "de-DE": ("Dein LNbits für unterwegs", "Dein Server. Deine Sats. Open Source."),
}


def font(name, size):
    return ImageFont.truetype(str(FONTS / name), size)


def background(seed, w=W, h=H, glow_at=None, glow_size=(520, 620)):
    img = Image.new("RGB", (w, h))
    px = ImageDraw.Draw(img)
    for y in range(h):
        t = y / (h - 1)
        px.line(
            [(0, y), (w, y)],
            fill=tuple(round(a + (b - a) * t) for a, b in zip(BG_TOP, BG_BOTTOM)),
        )

    # Soft ember glow behind the phone, moving a little from slide to slide.
    rnd = random.Random(seed)
    glow = Image.new("L", (w, h), 0)
    g = ImageDraw.Draw(glow)
    if glow_at:
        cx, cy = glow_at
    else:
        cx = w // 2 + rnd.randint(-160, 160)
        cy = 1150 + rnd.randint(-120, 120)
    gw, gh = glow_size
    g.ellipse([cx - gw, cy - gh, cx + gw, cy + gh], fill=120)
    glow = glow.filter(ImageFilter.GaussianBlur(round(220 * min(w, h) / min(W, H))))
    img = Image.composite(Image.new("RGB", (w, h), GLOW), img, glow)

    # Rising sparks (70 on a screenshot, fewer on smaller canvases).
    sparks = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    s = ImageDraw.Draw(sparks)
    for _ in range(max(20, round(70 * w * h / (W * H)))):
        x, y = rnd.randint(0, w), rnd.randint(round(320 * h / H), h)
        r = rnd.choice([2, 2, 3, 3, 4, 6])
        a = rnd.randint(60, 200)
        s.ellipse([x - r, y - r, x + r, y + r], fill=EMBER + (a,))
    sparks = Image.alpha_composite(
        sparks.filter(ImageFilter.GaussianBlur(6)), sparks.filter(ImageFilter.GaussianBlur(1))
    )
    return Image.alpha_composite(img.convert("RGBA"), sparks)


def rounded_mask(size, radius):
    m = Image.new("L", size, 0)
    ImageDraw.Draw(m).rounded_rectangle([0, 0, size[0] - 1, size[1] - 1], radius, fill=255)
    return m


def app_icon(size):
    """The launcher icon as on the home screen: the transparent logo on a dark
    rounded tile (the adaptive icon's background is black)."""
    tile = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    d = ImageDraw.Draw(tile)
    radius = round(size * 0.22)
    d.rounded_rectangle([0, 0, size - 1, size - 1], radius, fill=(30, 20, 22))
    d.rounded_rectangle([1, 1, size - 2, size - 2], radius - 1, outline=(92, 52, 34), width=3)
    logo_size = round(size * 0.86)
    logo = Image.open(ICON).convert("RGBA").resize((logo_size, logo_size), Image.LANCZOS)
    off = (size - logo_size) // 2
    tile.alpha_composite(logo, (off, off))
    return tile


def phone(shot, screen_h):
    """The screenshot in a slim dark phone body with a punch-hole camera."""
    shot = shot.convert("RGB")
    # Drop the near-black navigation bar strip (gesture handle included) at
    # the bottom.
    gray = shot.convert("L")
    bottom = shot.height - 4  # some captures end in a few lighter edge rows
    while bottom > shot.height // 2:
        row = gray.crop((0, bottom - 1, shot.width, bottom))
        if ImageStat.Stat(row).median[0] >= 9:
            break
        bottom -= 1
    shot = shot.crop((0, 0, shot.width, bottom))
    screen_w = round(shot.width * screen_h / shot.height)
    screen = shot.resize((screen_w, screen_h), Image.LANCZOS)
    bezel, radius = 18, 70
    pw, ph = screen_w + 2 * bezel, screen_h + 2 * bezel

    body = Image.new("RGBA", (pw + 8, ph), (0, 0, 0, 0))
    d = ImageDraw.Draw(body)
    # Side buttons on the right edge.
    d.rounded_rectangle([pw - 4, 260, pw + 6, 380], 4, fill=(52, 52, 58))
    d.rounded_rectangle([pw - 4, 430, pw + 6, 500], 4, fill=(52, 52, 58))
    d.rounded_rectangle([0, 0, pw - 1, ph - 1], radius, fill=(22, 22, 26))
    d.rounded_rectangle([2, 2, pw - 3, ph - 3], radius - 2, outline=(70, 70, 78), width=3)

    body.paste(screen, (bezel, bezel), rounded_mask(screen.size, radius - bezel))
    cam = pw // 2
    d.ellipse([cam - 13, bezel + 18, cam + 13, bezel + 44], fill=(8, 8, 10))
    d.ellipse([cam - 5, bezel + 26, cam + 1, bezel + 32], fill=(40, 44, 60))
    return body


def draw_headline(canvas, text, y):
    d = ImageDraw.Draw(canvas)
    # Shrink a long headline to keep it on one line, so every phone sits at
    # the same height; only wrap when even the smallest size doesn't fit.
    for size in range(74, 55, -2):
        f = font("seguibl.ttf", size)
        if d.textlength(text.replace("*", ""), font=f) <= W - 120:
            break
    words = []  # (word, colour)
    for i, chunk in enumerate(text.split("*")):
        words += [(w, EMBER if i % 2 else TEXT) for w in chunk.split(" ") if w]

    # Wrap onto more lines when it doesn't fit.
    lines, line = [], []
    for w in words:
        trial = line + [w]
        if line and d.textlength(" ".join(x for x, _ in trial), font=f) > W - 120:
            lines.append(line)
            line = [w]
        else:
            line = trial
    lines.append(line)

    for ln in lines:
        total = d.textlength(" ".join(x for x, _ in ln), font=f)
        x = (W - total) / 2
        for i, (w, c) in enumerate(ln):
            word = w + (" " if i < len(ln) - 1 else "")
            d.text((x, y), word, font=f, fill=c)
            x += d.textlength(word, font=f)
        y += 92
    return y


def make(locale, slide, raw, headline, subline):
    canvas = background(seed=slide * 7 + 3)
    d = ImageDraw.Draw(canvas)

    icon = Image.open(ROOT / "fastlane/metadata/android/en-US/images/icon.png").convert("RGBA")
    icon = icon.resize((64, 64), Image.LANCZOS)
    brand = font("seguisb.ttf", 34)
    label = "EmberSpark"
    bw = 64 + 14 + d.textlength(label, font=brand)
    bx = round((W - bw) / 2)
    canvas.alpha_composite(icon, (bx, 72))
    d.text((bx + 78, 84), label, font=brand, fill=SUBTEXT)

    y = draw_headline(canvas, headline, 176)
    sub = font("segoeui.ttf", 38)
    d.text((W / 2, y + 16), subline, font=sub, fill=SUBTEXT, anchor="ma")

    top = y + 110
    body = phone(Image.open(HERE / "raw" / locale / f"{raw}.png"), H - top - 70 - 36)
    px = (W - body.width) // 2

    shadow = Image.new("RGBA", canvas.size, (0, 0, 0, 0))
    ImageDraw.Draw(shadow).rounded_rectangle(
        [px + 10, top + 34, px + body.width - 2, top + body.height + 30], 80, fill=(0, 0, 0, 190)
    )
    canvas.alpha_composite(shadow.filter(ImageFilter.GaussianBlur(34)))
    canvas.alpha_composite(body, (px, top))

    lang = locale.split("-")[0].upper()
    out = ROOT / f"fastlane/metadata/android/{locale}/images/phoneScreenshots/{lang}_{slide}.png"
    out.parent.mkdir(parents=True, exist_ok=True)
    canvas.convert("RGB").save(out, optimize=True)
    return out


def feature_graphic(locale, tagline, line):
    fw, fh = 1024, 500
    canvas = background(seed=11, w=fw, h=fh, glow_at=(250, 300), glow_size=(300, 300))
    d = ImageDraw.Draw(canvas)

    shadow = Image.new("RGBA", canvas.size, (0, 0, 0, 0))
    ImageDraw.Draw(shadow).rounded_rectangle([96, 124, 376, 404], 62, fill=(0, 0, 0, 170))
    canvas.alpha_composite(shadow.filter(ImageFilter.GaussianBlur(24)))
    canvas.alpha_composite(app_icon(280), (90, 110))

    x, room = 440, fw - 440 - 40
    # The name shrinks until it fits next to the icon.
    for size in range(120, 70, -4):
        name = font("seguibl.ttf", size)
        if d.textlength("EmberSpark", font=name) <= room:
            break
    d.text((x, 240), "EmberSpark", font=name, fill=TEXT, anchor="ls")
    for size in range(46, 30, -2):
        tag = font("seguisb.ttf", size)
        if d.textlength(tagline, font=tag) <= room - 40:
            break
    d.text((x, 266), tagline, font=tag, fill=EMBER)
    d.text((x, 330), line, font=font("segoeui.ttf", 28), fill=SUBTEXT)

    out = ROOT / f"fastlane/metadata/android/{locale}/images/featureGraphic.png"
    out.parent.mkdir(parents=True, exist_ok=True)
    canvas.convert("RGB").save(out, optimize=True)
    return out


if __name__ == "__main__":
    for locale, slides in SLIDES.items():
        for slide, (raw, headline, subline) in enumerate(slides, start=1):
            print(make(locale, slide, raw, headline, subline).relative_to(ROOT))
        print(feature_graphic(locale, *FEATURE[locale]).relative_to(ROOT))
