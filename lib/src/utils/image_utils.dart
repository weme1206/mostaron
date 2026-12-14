import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

/// 读取图片文件的宽高（失败返回 null）。
///
/// 只解析文件头拿**原始**尺寸。原来用 `instantiateImageCodec(targetWidth: 1024)`
/// 解码再读宽高，拿到的是缩放后的尺寸（4000×3000 的照片会变成 1024×768），
/// 这个数字会写进消息附件、还会告诉模型「图片是 1024×768」，等于给了错的信息。
Future<(int, int)?> imageSizeOf(String path) async {
  try {
    final bytes = await File(path).readAsBytes();
    if (bytes.isEmpty) return null;
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    try {
      final desc = await ui.ImageDescriptor.encoded(buffer);
      final size = (desc.width, desc.height);
      desc.dispose();
      return size;
    } finally {
      buffer.dispose();
    }
  } catch (_) {
    return null;
  }
}

/// 把任意受支持的图片字节转换为 PNG 字节。
/// 转换失败（格式不支持/数据损坏）返回 null。
Future<Uint8List?> convertImageToPng(Uint8List bytes) async {
  if (bytes.isEmpty) return null;
  // 本身已是 PNG 直接返回
  if (bytes.length >= 8 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4E &&
      bytes[3] == 0x47) {
    return bytes;
  }
  try {
    final codec = await ui.instantiateImageCodec(bytes);
    final frame = await codec.getNextFrame();
    final image = frame.image;
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    if (data == null) return null;
    return data.buffer.asUint8List();
  } catch (_) {
    return null;
  }
}
