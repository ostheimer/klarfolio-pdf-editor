#!/usr/bin/env python3
"""Writes the large and the form-heavy synthetic PDF fixtures.

Plain uncompressed ASCII, no dependencies, byte-for-byte reproducible:
    python3 script/generate_performance_fixtures.py
"""
from pathlib import Path

FIXTURES = Path(__file__).resolve().parent.parent / "TestFixtures"

LARGE_PAGES = 600
LARGE_LINES = 45
FORM_PAGES = 20
FORM_ROWS = 15  # each row holds one text field and one checkbox


def write_pdf(path, objects):
    """objects[i] is the body of object i + 1; object 1 is the catalog."""
    out = bytearray(b"%PDF-1.4\n% Klarfolio synthetic QA fixture\n")
    offsets = []
    for number, body in enumerate(objects, start=1):
        offsets.append(len(out))
        out += f"{number} 0 obj\n{body}\nendobj\n".encode("ascii")
    xref = len(out)
    out += f"xref\n0 {len(objects) + 1}\n0000000000 65535 f \n".encode("ascii")
    for offset in offsets:
        out += f"{offset:010d} 00000 n \n".encode("ascii")
    out += (
        f"trailer\n<< /Size {len(objects) + 1} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n"
    ).encode("ascii")
    path.write_bytes(bytes(out))


def stream(lines):
    content = "\n".join(lines)
    return f"<< /Length {len(content)} >>\nstream\n{content}\nendstream"


def appearance(lines):
    content = "\n".join(lines)
    return (
        f"<< /Type /XObject /Subtype /Form /BBox [0 0 16 16] /Length {len(content)} >>\n"
        f"stream\n{content}\nendstream"
    )


def large_document():
    # 1 catalog, 2 page tree, 3 font, then (page, content) pairs.
    kids = " ".join(f"{4 + 2 * i} 0 R" for i in range(LARGE_PAGES))
    objects = [
        "<< /Type /Catalog /Pages 2 0 R >>",
        f"<< /Type /Pages /Count {LARGE_PAGES} /Kids [{kids}] >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    ]
    for page in range(1, LARGE_PAGES + 1):
        lines = ["BT", "/F1 11 Tf", "14 TL", "60 790 Td", f"(Seite {page} von {LARGE_PAGES}) Tj"]
        for line in range(1, LARGE_LINES + 1):
            lines.append(f"T* (Zeile {line:02d}: synthetischer Pruefsatz ohne Bedeutung, nur zum Messen.) Tj")
        if page % 100 == 0:
            lines.append("T* (Klarfolio-Nadel) Tj")
        lines.append("ET")
        objects.append(
            f"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] "
            f"/Resources << /Font << /F1 3 0 R >> >> /Contents {5 + 2 * (page - 1)} 0 R >>"
        )
        objects.append(stream(lines))
    write_pdf(FIXTURES / "fixture-large-600-pages.pdf", objects)


def form_document():
    # 1 catalog, 2 page tree, 3 font, 4 AcroForm, 5/6 checkbox appearances (on/off),
    # then per page: page, content, widgets.
    per_page = 2 + 2 * FORM_ROWS
    page_numbers = [7 + per_page * i for i in range(FORM_PAGES)]
    fields = [f"{p + 2 + n} 0 R" for p in page_numbers for n in range(2 * FORM_ROWS)]
    kids = " ".join(f"{p} 0 R" for p in page_numbers)
    objects = [
        "<< /Type /Catalog /Pages 2 0 R /AcroForm 4 0 R >>",
        f"<< /Type /Pages /Count {FORM_PAGES} /Kids [{kids}] >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        f"<< /Fields [{' '.join(fields)}] /NeedAppearances true "
        "/DR << /Font << /Helv 3 0 R >> >> /DA (/Helv 11 Tf 0 g) >>",
        appearance(["0.5 0.5 15 15 re S", "3 8 m 7 4 l 13 12 l S"]),
        appearance(["0.5 0.5 15 15 re S"]),
    ]
    for index, page_number in enumerate(page_numbers):
        page = index + 1
        widgets = " ".join(f"{page_number + 2 + n} 0 R" for n in range(2 * FORM_ROWS))
        objects.append(
            f"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] "
            f"/Resources << /Font << /F1 3 0 R >> >> /Contents {page_number + 1} 0 R /Annots [{widgets}] >>"
        )
        lines = ["BT", "/F1 14 Tf", "60 800 Td", f"(Klarfolio Formularseite {page}) Tj", "ET"]
        for row in range(1, FORM_ROWS + 1):
            lines.append(f"BT /F1 11 Tf 60 {780 - 46 * row} Td (Feld {page}.{row}) Tj ET")
        objects.append(stream(lines))
        for row in range(1, FORM_ROWS + 1):
            y = 772 - 46 * row
            objects.append(
                f"<< /Type /Annot /Subtype /Widget /FT /Tx /T (Text_{page}_{row}) /V () "
                f"/Rect [140 {y} 420 {y + 22}] /P {page_number} 0 R /F 4 /DA (/Helv 11 Tf 0 g) >>"
            )
            objects.append(
                f"<< /Type /Annot /Subtype /Widget /FT /Btn /T (Box_{page}_{row}) /V /Off /AS /Off "
                f"/AP << /N << /Yes 5 0 R /Off 6 0 R >> >> "
                f"/Rect [450 {y + 3} 466 {y + 19}] /P {page_number} 0 R /F 4 >>"
            )
    write_pdf(FIXTURES / "fixture-form-600-fields.pdf", objects)


if __name__ == "__main__":
    large_document()
    form_document()
