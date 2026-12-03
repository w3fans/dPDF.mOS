"""Generated raster fixtures from Fedora dPDF v0.1.64.

Source commit 5db152f5a9f7e29b7bc5394364f2d8d0c6d03be8.
The geometry and large-scan fixtures come from scripts/benchmark-reader.py.
The form and JPEG fixtures come from scripts/check-render-tiles.py.
"""
from pathlib import Path
import zlib


def geometry_fixture(sample, rotation, cropped, inherited, user_unit):
    boxes = b'/MediaBox [-30 -20 370 280] ' + (b'/CropBox [0 0 340 240] ' if cropped else b'')
    boxes += f'/Rotate {rotation} '.encode()
    content = b'BT /F1 16 Tf 40 120 Td (Reader geometry) Tj ET\n'
    return sample.write_pdf([
        b'<< /Type /Catalog /Pages 2 0 R >>',
        b'<< /Type /Pages /Count 1 /Kids [3 0 R] ' + (boxes if inherited else b'') + b'>>',
        b'<< /Type /Page /Parent 2 0 R ' + (b'' if inherited else boxes) +
        f'/UserUnit {user_unit} '.encode() + b'/Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>',
        b'<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
        f'<< /Length {len(content)} >>\nstream\n'.encode() + content + b'endstream',
    ])



def image_fixture(sample, count=50):
    """One generated large scan, shared across pages; never private photo data."""
    compressor = zlib.compressobj()
    chunks = []
    for y in range(2400):
        row = bytearray(bytes((240, 245, 250)) * 3200)
        if y % 40 < 8:
            row[300:9300] = bytes((20 + (y // 40 * 40) % 180, 60, 150)) * 3000
        chunks.append(compressor.compress(row))
    chunks.append(compressor.flush())
    scan = b''.join(chunks)
    stream = b'q 532 0 0 399 40 190 cm /Scan Do Q\n'
    objects = [b'<< /Type /Catalog /Pages 2 0 R >>', b'',
               f'<< /Type /XObject /Subtype /Image /Width 3200 /Height 2400 /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /FlateDecode /Length {len(scan)} >>\nstream\n'.encode() + scan + b'\nendstream']
    pages = []
    for _ in range(count):
        index = len(objects) + 1
        pages.append(index)
        objects.extend([
            f'<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /XObject << /Scan 3 0 R >> >> /Contents {index+1} 0 R >>'.encode(),
            f'<< /Length {len(stream)} >>\nstream\n'.encode() + stream + b'endstream'])
    objects[1] = f'<< /Type /Pages /Count {count} /Kids [{" ".join(f"{n} 0 R" for n in pages)}] >>'.encode()
    return sample.write_pdf(objects)



def form_fixture(sample):
    text = b'BT /Helv 18 Tf 40 340 Td (Generated form and annotation fixture) Tj ET\n'
    appearance = b'q 0.8 0.9 0.3 rg 0 0 340 60 re f Q\nBT /Helv 18 Tf 12 22 Td (FORM FIELD ALPHA) Tj ET\n'
    return sample.write_pdf([
        b'<< /Type /Catalog /Pages 2 0 R /AcroForm 9 0 R >>',
        b'<< /Type /Pages /Count 1 /Kids [4 0 R] >>',
        b'<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
        b'<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 400] /Resources << /Font << /Helv 3 0 R >> >> /Contents 5 0 R /Annots [6 0 R 7 0 R] >>',
        f'<< /Length {len(text)} >>\nstream\n'.encode() + text + b'endstream',
        b'<< /Type /Annot /Subtype /Widget /FT /Tx /T (GeneratedField) /V (FORM FIELD ALPHA) /Rect [80 220 420 280] /P 4 0 R /F 4 /DA (/Helv 18 Tf 0 g) /AP << /N 8 0 R >> >>',
        b'<< /Type /Annot /Subtype /Square /Rect [80 70 420 150] /C [0 0 1] /Border [0 0 2] /F 4 >>',
        f'<< /Type /XObject /Subtype /Form /BBox [0 0 340 60] /Resources << /Font << /Helv 3 0 R >> >> /Length {len(appearance)} >>\nstream\n'.encode() + appearance + b'endstream',
        b'<< /Fields [6 0 R] /DR << /Font << /Helv 3 0 R >> >> /DA (/Helv 18 Tf 0 g) >>'])


def jpeg_fixture(sample):
    # Existing generated photo fixture, also used by check-pages.py (400x200).
    jpeg = Path(__file__).with_name('page-photo.jpg').read_bytes()
    content = b'q 532 0 0 266 40 200 cm /Photo Do Q\n'
    return sample.write_pdf([
        b'<< /Type /Catalog /Pages 2 0 R >>',
        b'<< /Type /Pages /Count 1 /Kids [3 0 R] >>',
        b'<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /XObject << /Photo 4 0 R >> >> /Contents 5 0 R >>',
        f'<< /Type /XObject /Subtype /Image /Width 400 /Height 200 /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /DCTDecode /Length {len(jpeg)} >>\nstream\n'.encode() + jpeg + b'\nendstream',
        f'<< /Length {len(content)} >>\nstream\n'.encode() + content + b'endstream'])


def cases(sample):
    for rotation in (0, 90, 180, 270):
        for cropped in (False, True):
            for unit in (0.5, 2):
                yield (f'geometry-{rotation}-{cropped}-{unit}',
                       geometry_fixture(sample, rotation, cropped, True, unit))
    yield 'large-image', image_fixture(sample, 1)
    yield 'jpeg-image', jpeg_fixture(sample)
    yield 'form-annotation', form_fixture(sample)
