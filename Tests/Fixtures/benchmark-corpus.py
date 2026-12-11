"""Vector, mixed-geometry and buffer fixtures from Fedora dPDF v0.1.70.

Source: scripts/benchmark-reader.py and scripts/benchmark-buffers.py
at 72bc311f4e992c555192c6097d63cf83594f0735.
"""


def vector_fixture(sample, count=50, detail=1000, landmarks=False):
    content = b'BT /F1 20 Tf 40 740 Td (Generated vector contract) Tj ET\n'
    content += b'0.6 0.6 0.6 RG 0.2 w\n'
    content += b''.join(f'{40+i%50*10} {160+i//50*14} 8 10 re S\n'.encode() for i in range(detail))
    if landmarks:
        for fx, fy, color in [(.51, .51, '1 0 1'), (.49, .49, '0 1 1')]:
            content += f'q {color} rg {fx*612-1:.6f} {(1-fy)*792-1:.6f} 2 2 re f Q\n'.encode()
    objects = [b'<< /Type /Catalog /Pages 2 0 R >>', b'', b'<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>']
    pages = []
    for _ in range(count):
        index = len(objects)+1
        pages.append(index)
        objects.append(f'<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 3 0 R >> >> /Contents {index+1} 0 R >>'.encode())
        objects.append(f'<< /Length {len(content)} >>\nstream\n'.encode()+content+b'endstream')
    objects[1] = f'<< /Type /Pages /Count {count} /Kids [{" ".join(f"{n} 0 R" for n in pages)}] >>'.encode()
    return sample.write_pdf(objects)


def buffer_fixture(sample):
    padding = 64 * 1024 * 1024
    content = b'BT /F1 16 Tf 40 240 Td (Generated reader buffer memory probe) Tj ET\n'
    return sample.write_pdf([
        b'<< /Type /Catalog /Pages 2 0 R /DPDFMemoryProbe 6 0 R >>',
        b'<< /Type /Pages /Count 1 /Kids [3 0 R] >>',
        b'<< /Type /Page /Parent 2 0 R /MediaBox [0 0 400 300] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>',
        b'<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
        f'<< /Length {len(content)} >>\nstream\n'.encode() + content + b'endstream',
        f'<< /Length {padding} >>\nstream\n'.encode() + b'X' * padding + b'\nendstream',
    ])


def mixed_fixture(sample, count=300):
    objects = [b'<< /Type /Catalog /Pages 2 0 R >>', b'',
               b'<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>']
    pages = []
    for n in range(count):
        index = len(objects) + 1
        pages.append(index)
        width, height = [(612, 792), (792, 612), (420, 1190)][n % 3]
        stream = f'BT /F1 16 Tf 40 180 Td (Mixed geometry page {n+1}) Tj ET\n'.encode()
        objects.extend([
            f'<< /Type /Page /Parent 2 0 R /MediaBox [-20 -10 {width} {height}] /CropBox [0 0 {width-20} {height-10}] /Rotate {(n%4)*90} /UserUnit {0.5 if n%2 else 2} /Resources << /Font << /F1 3 0 R >> >> /Contents {index+1} 0 R >>'.encode(),
            f'<< /Length {len(stream)} >>\nstream\n'.encode() + stream + b'endstream'])
    objects[1] = f'<< /Type /Pages /Count {count} /Kids [{" ".join(f"{n} 0 R" for n in pages)}] >>'.encode()
    return sample.write_pdf(objects)
