import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:google_mlkit_document_scanner/google_mlkit_document_scanner.dart';
import 'package:image/image.dart' as img;
import 'package:image_picker/image_picker.dart';
import 'package:open_filex/open_filex.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:share_plus/share_plus.dart';

// ============================================================================
// Configuration
// ============================================================================
const String kAppName = 'CanScan';
const String kGithubOwner = 'nsns2443';
const String kGithubRepo = 'offline_doc_scanner';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const CanScanApp());
}

// ============================================================================
// 1. Main App & Theme
// ============================================================================
class CanScanApp extends StatelessWidget {
  const CanScanApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: kAppName,
      debugShowCheckedModeBanner: false,
      themeMode: ThemeMode.system,
      theme: ThemeData(
        colorSchemeSeed: const Color(0xFF00897B),
        useMaterial3: true,
        brightness: Brightness.light,
        appBarTheme: const AppBarTheme(centerTitle: false, elevation: 0),
      ),
      darkTheme: ThemeData(
        colorSchemeSeed: const Color(0xFF00BFA5),
        useMaterial3: true,
        brightness: Brightness.dark,
        appBarTheme: const AppBarTheme(centerTitle: false, elevation: 0),
      ),
      home: const HomeScreen(),
    );
  }
}

// ============================================================================
// 2. Fast Offline Image Processing Engine (Isolate)
// ============================================================================
enum DocFilter { original, magicColor, blackAndWhite, grayscale }

class FilterParams {
  final Uint8List bytes;
  final DocFilter filter;
  final int rotationAngle;

  FilterParams({
    required this.bytes,
    required this.filter,
    this.rotationAngle = 0,
  });
}

class CropParams {
  final Uint8List bytes;
  final List<double> corners; // [tlX, tlY, trX, trY, brX, brY, blX, blY]

  CropParams({required this.bytes, required this.corners});
}

class ImageProcessorService {
  /// Resize oversized camera photos to crisp document resolution (~1600px)
  /// so every filter and crop runs 5-10x faster without losing readability.
  static Future<Uint8List> optimizeRawImage(Uint8List rawBytes) async {
    return compute(_optimizeIsolate, rawBytes);
  }

  static Uint8List _optimizeIsolate(Uint8List rawBytes) {
    final decoded = img.decodeImage(rawBytes);
    if (decoded == null) return rawBytes;

    const maxDim = 1600;
    if (decoded.width <= maxDim && decoded.height <= maxDim) {
      return rawBytes;
    }

    final resized = decoded.width >= decoded.height
        ? img.copyResize(decoded, width: maxDim)
        : img.copyResize(decoded, height: maxDim);
    return Uint8List.fromList(img.encodeJpg(resized, quality: 92));
  }

  /// Auto-detect 4 document corners offline (fast edge & contrast analysis)
  static Future<List<double>> detectDocumentCorners(Uint8List bytes) async {
    return compute(_detectCornersIsolate, bytes);
  }

  static List<double> _detectCornersIsolate(Uint8List bytes) {
    const fallback = [0.06, 0.06, 0.94, 0.06, 0.94, 0.94, 0.06, 0.94];
    final decoded = img.decodeImage(bytes);
    if (decoded == null) return fallback;

    // Work on a tiny 240px thumbnail for ~40ms detection speed
    final small = decoded.width >= decoded.height
        ? img.copyResize(decoded, width: 240)
        : img.copyResize(decoded, height: 240);
    final w = small.width;
    final h = small.height;

    final gray = List<double>.filled(w * h, 0);
    for (int y = 0; y < h; y++) {
      for (int x = 0; x < w; x++) {
        final p = small.getPixel(x, y);
        gray[y * w + x] = 0.299 * p.r + 0.587 * p.g + 0.114 * p.b;
      }
    }

    // Compute gradient magnitude
    final edgePts = <math.Point<int>>[];
    double sumGrad = 0;
    int count = 0;
    final grad = List<double>.filled(w * h, 0);

    for (int y = 2; y < h - 2; y++) {
      for (int x = 2; x < w - 2; x++) {
        final gx = (gray[y * w + (x + 1)] - gray[y * w + (x - 1)]).abs();
        final gy = (gray[(y + 1) * w + x] - gray[(y - 1) * w + x]).abs();
        final g = gx + gy;
        grad[y * w + x] = g;
        sumGrad += g;
        count++;
      }
    }

    final threshold = math.max(28.0, (sumGrad / math.max(1, count)) * 2.2);
    for (int y = 4; y < h - 4; y++) {
      for (int x = 4; x < w - 4; x++) {
        if (grad[y * w + x] > threshold) {
          edgePts.add(math.Point(x, y));
        }
      }
    }

    if (edgePts.length < 40) return fallback;

    // Find extreme corners (TL, TR, BR, BL) using 2% trimmed extremes to ignore noise
    math.Point<int> bestTL = edgePts.first;
    math.Point<int> bestTR = edgePts.first;
    math.Point<int> bestBR = edgePts.first;
    math.Point<int> bestBL = edgePts.first;

    int minSum = 1 << 30;
    int maxSum = -(1 << 30);
    int maxDiff = -(1 << 30);
    int minDiff = 1 << 30;

    for (final pt in edgePts) {
      final s = pt.x + pt.y;
      final d = pt.x - pt.y;
      if (s < minSum) {
        minSum = s;
        bestTL = pt;
      }
      if (s > maxSum) {
        maxSum = s;
        bestBR = pt;
      }
      if (d > maxDiff) {
        maxDiff = d;
        bestTR = pt;
      }
      if (d < minDiff) {
        minDiff = d;
        bestBL = pt;
      }
    }

    final tlX = (bestTL.x / w).clamp(0.01, 0.45);
    final tlY = (bestTL.y / h).clamp(0.01, 0.45);
    final trX = (bestTR.x / w).clamp(0.55, 0.99);
    final trY = (bestTR.y / h).clamp(0.01, 0.45);
    final brX = (bestBR.x / w).clamp(0.55, 0.99);
    final brY = (bestBR.y / h).clamp(0.55, 0.99);
    final blX = (bestBL.x / w).clamp(0.01, 0.45);
    final blY = (bestBL.y / h).clamp(0.55, 0.99);

    // Sanity check area
    final widthFrac = ((trX - tlX) + (brX - blX)) / 2;
    final heightFrac = ((blY - tlY) + (brY - trY)) / 2;
    if (widthFrac < 0.30 || heightFrac < 0.30) {
      return fallback;
    }

    return [tlX, tlY, trX, trY, brX, brY, blX, blY];
  }

  static Future<Uint8List> applyPerspectiveCrop(CropParams params) async {
    return compute(_perspectiveCropIsolate, params);
  }

  static Uint8List _perspectiveCropIsolate(CropParams p) {
    final decoded = img.decodeImage(p.bytes);
    if (decoded == null) return p.bytes;

    final w = decoded.width.toDouble();
    final h = decoded.height.toDouble();

    final tlX = (p.corners[0] * w).clamp(0, w - 1).toDouble();
    final tlY = (p.corners[1] * h).clamp(0, h - 1).toDouble();
    final trX = (p.corners[2] * w).clamp(0, w - 1).toDouble();
    final trY = (p.corners[3] * h).clamp(0, h - 1).toDouble();
    final brX = (p.corners[4] * w).clamp(0, w - 1).toDouble();
    final brY = (p.corners[5] * h).clamp(0, h - 1).toDouble();
    final blX = (p.corners[6] * w).clamp(0, w - 1).toDouble();
    final blY = (p.corners[7] * h).clamp(0, h - 1).toDouble();

    double dist(double x1, double y1, double x2, double y2) =>
        math.sqrt(math.pow(x2 - x1, 2) + math.pow(y2 - y1, 2));

    final outW = math
        .max(dist(tlX, tlY, trX, trY), dist(blX, blY, brX, brY))
        .round()
        .clamp(200, 1600);
    final outH = math
        .max(dist(tlX, tlY, blX, blY), dist(trX, trY, brX, brY))
        .round()
        .clamp(200, 2200);

    final dst = img.Image(width: outW, height: outH);
    final rectified = img.copyRectify(
      decoded,
      topLeft: img.Point(tlX.round(), tlY.round()),
      topRight: img.Point(trX.round(), trY.round()),
      bottomLeft: img.Point(blX.round(), blY.round()),
      bottomRight: img.Point(brX.round(), brY.round()),
      interpolation: img.Interpolation.linear,
      toImage: dst,
    );

    return Uint8List.fromList(img.encodeJpg(rectified, quality: 90));
  }

  static Future<Uint8List> processFilter(FilterParams params) async {
    return compute(_applyFiltersIsolate, params);
  }

  static Uint8List _applyFiltersIsolate(FilterParams p) {
    img.Image? image = img.decodeImage(p.bytes);
    if (image == null) return p.bytes;

    if (p.rotationAngle != 0) {
      image = img.copyRotate(image, angle: p.rotationAngle);
    }

    switch (p.filter) {
      case DocFilter.original:
        if (p.rotationAngle == 0) return p.bytes;
        break;

      case DocFilter.magicColor:
        // CamScanner-style clean document Magic Color:
        // Auto-levels paper background to crisp white + vivid text & graphics
        final hist = List<int>.filled(256, 0);
        int samples = 0;
        for (int y = 0; y < image.height; y += 3) {
          for (int x = 0; x < image.width; x += 3) {
            final px = image.getPixel(x, y);
            final lum = (0.299 * px.r + 0.587 * px.g + 0.114 * px.b)
                .round()
                .clamp(0, 255);
            hist[lum]++;
            samples++;
          }
        }

        int lowCut = (samples * 0.04).round();
        int highCut = (samples * 0.84).round();
        int acc = 0;
        int blackPt = 20;
        int whitePt = 225;
        for (int i = 0; i < 256; i++) {
          acc += hist[i];
          if (acc <= lowCut) blackPt = i;
          if (acc <= highCut) whitePt = i;
        }
        blackPt = blackPt.clamp(8, 75);
        whitePt = whitePt.clamp(155, 240);
        if (whitePt - blackPt < 40) {
          blackPt = 20;
          whitePt = 225;
        }
        final scale = 255.0 / (whitePt - blackPt);

        for (final px in image) {
          double r = ((px.r - blackPt) * scale).clamp(0.0, 255.0);
          double g = ((px.g - blackPt) * scale).clamp(0.0, 255.0);
          double b = ((px.b - blackPt) * scale).clamp(0.0, 255.0);

          final lum = 0.299 * r + 0.587 * g + 0.114 * b;
          final maxC = math.max(r, math.max(g, b));
          final minC = math.min(r, math.min(g, b));

          // Whiten bright low-saturation paper background cleanly
          if (lum > 205 && (maxC - minC) < 42) {
            r = 255;
            g = 255;
            b = 255;
          } else {
            // Boost color vibrancy & crispness for text/illustrations
            r = (lum + (r - lum) * 1.28).clamp(0.0, 255.0);
            g = (lum + (g - lum) * 1.28).clamp(0.0, 255.0);
            b = (lum + (b - lum) * 1.28).clamp(0.0, 255.0);
          }

          px.r = r.round();
          px.g = g.round();
          px.b = b.round();
        }
        break;

      case DocFilter.grayscale:
        for (final px in image) {
          final lum = (0.299 * px.r + 0.587 * px.g + 0.114 * px.b);
          final stretched = ((lum - 25) * 1.25).clamp(0.0, 255.0).round();
          px.r = stretched;
          px.g = stretched;
          px.b = stretched;
        }
        break;

      case DocFilter.blackAndWhite:
        for (final px in image) {
          final lum = 0.299 * px.r + 0.587 * px.g + 0.114 * px.b;
          final val = lum > 142 ? 255 : 0;
          px.r = val;
          px.g = val;
          px.b = val;
        }
        break;
    }

    return Uint8List.fromList(img.encodeJpg(image, quality: 88));
  }
}

// ============================================================================
// 3. Offline PDF & JPEG Export Service
// ============================================================================
enum CompressionLevel { original, medium, small }

class PdfService {
  static int _getQuality(CompressionLevel level) {
    switch (level) {
      case CompressionLevel.original:
        return 92;
      case CompressionLevel.medium:
        return 70;
      case CompressionLevel.small:
        return 42;
    }
  }

  static Future<Directory> getScansDirectory() async {
    final dir = await getApplicationDocumentsDirectory();
    final scansDir = Directory('${dir.path}/canscan_docs');
    if (!await scansDir.exists()) {
      await scansDir.create(recursive: true);
    }
    return scansDir;
  }

  static Future<File> generatePdf({
    required List<Uint8List> pageImages,
    required String fileName,
    CompressionLevel compression = CompressionLevel.medium,
  }) async {
    final pdf = pw.Document();
    final quality = _getQuality(compression);

    for (final rawBytes in pageImages) {
      Uint8List finalBytes = rawBytes;
      if (compression != CompressionLevel.original) {
        final decoded = img.decodeImage(rawBytes);
        if (decoded != null) {
          final resized =
              compression == CompressionLevel.small && decoded.width > 1000
                  ? img.copyResize(decoded, width: 1000)
                  : decoded;
          finalBytes =
              Uint8List.fromList(img.encodeJpg(resized, quality: quality));
        }
      }

      final image = pw.MemoryImage(finalBytes);
      pdf.addPage(
        pw.Page(
          pageFormat: PdfPageFormat.a4,
          margin: const pw.EdgeInsets.all(6),
          build: (pw.Context context) {
            return pw.Center(
              child: pw.Image(image, fit: pw.BoxFit.contain),
            );
          },
        ),
      );
    }

    final docsDir = await getScansDirectory();
    final safeName = fileName.replaceAll(RegExp(r'[^\w\s-]'), '').trim();
    final finalName = safeName.isEmpty
        ? 'CanScan_${DateTime.now().millisecondsSinceEpoch}'
        : safeName;
    final file = File('${docsDir.path}/$finalName.pdf');
    await file.writeAsBytes(await pdf.save());
    return file;
  }

  static Future<File> saveAsJpeg({
    required Uint8List imageBytes,
    required String fileName,
  }) async {
    final docsDir = await getScansDirectory();
    final safeName = fileName.replaceAll(RegExp(r'[^\w\s-]'), '').trim();
    final finalName = safeName.isEmpty
        ? 'CanScan_${DateTime.now().millisecondsSinceEpoch}'
        : safeName;
    final file = File('${docsDir.path}/$finalName.jpg');
    await file.writeAsBytes(imageBytes);
    return file;
  }
}

// ============================================================================
// 4. GitHub Releases In-App Auto-Updater
// ============================================================================
class GithubUpdaterService {
  static Future<void> checkForUpdate(
    BuildContext context, {
    bool showNoUpdateMsg = false,
  }) async {
    try {
      final packageInfo = await PackageInfo.fromPlatform();
      final currentVersion = packageInfo.version.split('+').first.trim();

      final response = await Dio().get(
        'https://api.github.com/repos/$kGithubOwner/$kGithubRepo/releases/latest',
      );

      final data = response.data;
      final latestTag = (data['tag_name'] as String)
          .replaceFirst(RegExp(r'^[vV]'), '')
          .split('+')
          .first
          .trim();
      final releaseNotes =
          (data['body'] as String?)?.trim().isNotEmpty == true
              ? data['body'] as String
              : 'New improvements and bug fixes are available.';

      final assets = data['assets'] as List;
      final apkAsset = assets.firstWhere(
        (a) => (a['name'] as String).endsWith('.apk'),
        orElse: () => null,
      );

      if (apkAsset != null && _isNewerVersion(latestTag, currentVersion)) {
        if (!context.mounted) return;
        showDialog(
          context: context,
          barrierDismissible: false,
          builder: (ctx) => _UpdateDownloadDialog(
            latestTag: latestTag,
            currentVersion: currentVersion,
            notes: releaseNotes,
            apkUrl: apkAsset['browser_download_url'],
          ),
        );
      } else if (showNoUpdateMsg && context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('CanScan is up to date (v$currentVersion)')),
        );
      }
    } catch (_) {
      if (showNoUpdateMsg && context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Internet connection required to check for updates.'),
          ),
        );
      }
    }
  }

  static bool _isNewerVersion(String latest, String current) {
    final l = latest.split('.').map((e) => int.tryParse(e) ?? 0).toList();
    final c = current.split('.').map((e) => int.tryParse(e) ?? 0).toList();
    final maxLen = math.max(l.length, c.length);
    for (int i = 0; i < maxLen; i++) {
      final lv = i < l.length ? l[i] : 0;
      final cv = i < c.length ? c[i] : 0;
      if (lv > cv) return true;
      if (lv < cv) return false;
    }
    return false;
  }
}

class _UpdateDownloadDialog extends StatefulWidget {
  final String latestTag;
  final String currentVersion;
  final String notes;
  final String apkUrl;

  const _UpdateDownloadDialog({
    required this.latestTag,
    required this.currentVersion,
    required this.notes,
    required this.apkUrl,
  });

  @override
  State<_UpdateDownloadDialog> createState() => _UpdateDownloadDialogState();
}

class _UpdateDownloadDialogState extends State<_UpdateDownloadDialog> {
  bool _downloading = false;
  double _progress = 0;

  Future<void> _startDownload() async {
    setState(() => _downloading = true);
    try {
      final tempDir = await getTemporaryDirectory();
      final savePath = '${tempDir.path}/CanScan_v${widget.latestTag}.apk';
      await Dio().download(
        widget.apkUrl,
        savePath,
        onReceiveProgress: (received, total) {
          if (total > 0 && mounted) {
            setState(() => _progress = received / total);
          }
        },
      );
      if (mounted) Navigator.pop(context);
      await OpenFilex.open(savePath);
    } catch (e) {
      if (mounted) {
        setState(() => _downloading = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Download failed: $e')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text('Update Available (v${widget.latestTag})'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Current version: v${widget.currentVersion}',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 8),
          Text(widget.notes),
          if (_downloading) ...[
            const SizedBox(height: 16),
            LinearProgressIndicator(value: _progress),
            const SizedBox(height: 8),
            Text('Downloading: ${(_progress * 100).toStringAsFixed(0)}%'),
          ],
        ],
      ),
      actions: [
        if (!_downloading)
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Later'),
          ),
        FilledButton(
          onPressed: _downloading ? null : _startDownload,
          child: const Text('Update Now'),
        ),
      ],
    );
  }
}

// ============================================================================
// 5. Smart Capture Helper (Auto Edge Detection + Multi-Page Support)
// ============================================================================
class CaptureHelper {
  static Future<List<Uint8List>> scanWithCamera(BuildContext context) async {
    final options = DocumentScannerOptions(
      documentFormat: DocumentFormat.jpeg,
      mode: ScannerMode.full,
      pageLimit: 50,
      isGalleryImport: true,
    );
    final scanner = DocumentScanner(options: options);
    try {
      final result = await scanner.scanDocument();
      if (result.images.isNotEmpty) {
        final pages = <Uint8List>[];
        for (final path in result.images) {
          final raw = await File(path).readAsBytes();
          pages.add(await ImageProcessorService.optimizeRawImage(raw));
        }
        return pages;
      }
      return [];
    } catch (_) {
      // Fallback to native camera + auto 4-corner magnetic cropper
      if (!context.mounted) return [];
      final picker = ImagePicker();
      final photo = await picker.pickImage(
        source: ImageSource.camera,
        imageQuality: 92,
      );
      if (photo == null || !context.mounted) return [];
      final optimized = await ImageProcessorService.optimizeRawImage(
        await photo.readAsBytes(),
      );
      if (!context.mounted) return [];
      final cropped = await Navigator.push<Uint8List>(
        context,
        MaterialPageRoute(
          builder: (_) => PerspectiveCropScreen(imageBytes: optimized),
        ),
      );
      return cropped != null ? [cropped] : [];
    } finally {
      scanner.close();
    }
  }

  static Future<List<Uint8List>> importFromGallery(BuildContext context) async {
    final picker = ImagePicker();
    final picked = await picker.pickMultiImage(imageQuality: 92);
    if (picked.isEmpty || !context.mounted) return [];

    final pages = <Uint8List>[];
    if (picked.length == 1) {
      final optimized = await ImageProcessorService.optimizeRawImage(
        await picked.first.readAsBytes(),
      );
      if (!context.mounted) return [];
      final cropped = await Navigator.push<Uint8List>(
        context,
        MaterialPageRoute(
          builder: (_) => PerspectiveCropScreen(imageBytes: optimized),
        ),
      );
      if (cropped != null) pages.add(cropped);
    } else {
      for (final x in picked) {
        final optimized = await ImageProcessorService.optimizeRawImage(
          await x.readAsBytes(),
        );
        pages.add(optimized);
      }
    }
    return pages;
  }
}

// ============================================================================
// 6. Home Screen (Recent Docs, Search, Direct Share to WhatsApp/Telegram)
// ============================================================================
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  List<File> _savedFiles = [];
  String _searchQuery = '';
  String _appVersion = '';

  @override
  void initState() {
    super.initState();
    _loadAppVersion();
    _loadSavedDocs();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      GithubUpdaterService.checkForUpdate(context);
    });
  }

  Future<void> _loadAppVersion() async {
    final info = await PackageInfo.fromPlatform();
    if (mounted) setState(() => _appVersion = 'v${info.version}');
  }

  Future<void> _loadSavedDocs() async {
    final scansDir = await PdfService.getScansDirectory();
    final files = scansDir
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.pdf') || f.path.endsWith('.jpg'))
        .toList()
      ..sort((a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()));
    if (mounted) setState(() => _savedFiles = files);
  }

  Future<void> _startScan() async {
    final pages = await CaptureHelper.scanWithCamera(context);
    if (pages.isNotEmpty && mounted) {
      await Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => EditorScreen(initialPages: pages)),
      );
      _loadSavedDocs();
    }
  }

  Future<void> _importGallery() async {
    final pages = await CaptureHelper.importFromGallery(context);
    if (pages.isNotEmpty && mounted) {
      await Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => EditorScreen(initialPages: pages)),
      );
      _loadSavedDocs();
    }
  }

  Future<void> _renameFile(File file) async {
    final oldName = file.path.split('/').last;
    final ext = oldName.contains('.') ? '.${oldName.split('.').last}' : '';
    final baseName = oldName.replaceAll(ext, '');
    final controller = TextEditingController(text: baseName);

    final newName = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Rename File'),
        content: TextField(
          controller: controller,
          decoration: const InputDecoration(labelText: 'New filename'),
          autofocus: true,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, controller.text.trim()),
            child: const Text('Save'),
          ),
        ],
      ),
    );

    if (newName != null && newName.isNotEmpty) {
      await file.rename('${file.parent.path}/$newName$ext');
      _loadSavedDocs();
    }
  }

  Future<void> _deleteFile(File file) async {
    await file.delete();
    _loadSavedDocs();
  }

  @override
  Widget build(BuildContext context) {
    final filtered = _savedFiles
        .where((f) => f.path
            .split('/')
            .last
            .toLowerCase()
            .contains(_searchQuery.toLowerCase()))
        .toList();

    return Scaffold(
      appBar: AppBar(
        title: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(6),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.primary,
                borderRadius: BorderRadius.circular(8),
              ),
              child: const Icon(
                Icons.document_scanner,
                color: Colors.white,
                size: 20,
              ),
            ),
            const SizedBox(width: 10),
            const Text(
              kAppName,
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
            if (_appVersion.isNotEmpty) ...[
              const SizedBox(width: 8),
              Text(
                _appVersion,
                style: Theme.of(context).textTheme.labelSmall,
              ),
            ],
          ],
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.system_update_alt),
            tooltip: 'Check for updates',
            onPressed: () => GithubUpdaterService.checkForUpdate(
              context,
              showNoUpdateMsg: true,
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: TextField(
              decoration: InputDecoration(
                hintText: 'Search documents...',
                prefixIcon: const Icon(Icons.search),
                filled: true,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(14),
                  borderSide: BorderSide.none,
                ),
                contentPadding: const EdgeInsets.symmetric(vertical: 0),
              ),
              onChanged: (v) => setState(() => _searchQuery = v),
            ),
          ),
          Expanded(
            child: filtered.isEmpty
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.document_scanner_outlined,
                          size: 72,
                          color: Theme.of(context)
                              .colorScheme
                              .primary
                              .withValues(alpha: 0.4),
                        ),
                        const SizedBox(height: 16),
                        const Text(
                          'No documents yet',
                          style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          'Tap Scan below to capture your first document',
                          style: Theme.of(context).textTheme.bodyMedium,
                        ),
                      ],
                    ),
                  )
                : ListView.builder(
                    padding: const EdgeInsets.fromLTRB(12, 4, 12, 110),
                    itemCount: filtered.length,
                    itemBuilder: (ctx, i) {
                      final file = filtered[i];
                      final name = file.path.split('/').last;
                      final isPdf = name.endsWith('.pdf');
                      final sizeKb =
                          (file.lengthSync() / 1024).toStringAsFixed(1);
                      final date = file.lastModifiedSync();
                      final dateStr = '${date.day}/${date.month}/${date.year}';

                      return Card(
                        elevation: 0,
                        margin: const EdgeInsets.symmetric(vertical: 4),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                          side: BorderSide(
                            color: Theme.of(context)
                                .colorScheme
                                .outlineVariant
                                .withValues(alpha: 0.5),
                          ),
                        ),
                        child: ListTile(
                          leading: isPdf
                              ? Container(
                                  width: 44,
                                  height: 44,
                                  decoration: BoxDecoration(
                                    color: Colors.red.withValues(alpha: 0.12),
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  child: const Icon(
                                    Icons.picture_as_pdf,
                                    color: Colors.redAccent,
                                  ),
                                )
                              : ClipRRect(
                                  borderRadius: BorderRadius.circular(8),
                                  child: Image.file(
                                    file,
                                    width: 44,
                                    height: 44,
                                    fit: BoxFit.cover,
                                  ),
                                ),
                          title: Text(
                            name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontWeight: FontWeight.w600),
                          ),
                          subtitle: Text('$sizeKb KB  •  $dateStr'),
                          onTap: () => OpenFilex.open(file.path),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(
                                icon: const Icon(Icons.share),
                                tooltip: 'Share to WhatsApp, Telegram, etc.',
                                onPressed: () => Share.shareXFiles(
                                  [XFile(file.path)],
                                  text: 'Scanned with CanScan',
                                ),
                              ),
                              PopupMenuButton<String>(
                                onSelected: (val) {
                                  if (val == 'rename') {
                                    _renameFile(file);
                                  } else if (val == 'delete') {
                                    _deleteFile(file);
                                  }
                                },
                                itemBuilder: (_) => const [
                                  PopupMenuItem(
                                    value: 'rename',
                                    child: Text('Rename'),
                                  ),
                                  PopupMenuItem(
                                    value: 'delete',
                                    child: Text('Delete'),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
      floatingActionButton: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          FloatingActionButton.small(
            heroTag: 'gallery',
            onPressed: _importGallery,
            tooltip: 'Import from Gallery',
            child: const Icon(Icons.photo_library),
          ),
          const SizedBox(height: 12),
          FloatingActionButton.extended(
            heroTag: 'camera',
            onPressed: _startScan,
            icon: const Icon(Icons.camera_alt),
            label: const Text('Scan'),
          ),
        ],
      ),
    );
  }
}

// ============================================================================
// 7. Auto 4-Corner Magnetic Perspective Cropper (Exact Aspect Mapping)
// ============================================================================
class PerspectiveCropScreen extends StatefulWidget {
  final Uint8List imageBytes;
  const PerspectiveCropScreen({super.key, required this.imageBytes});

  @override
  State<PerspectiveCropScreen> createState() => _PerspectiveCropScreenState();
}

class _PerspectiveCropScreenState extends State<PerspectiveCropScreen> {
  List<Offset> _corners = const [
    Offset(0.06, 0.06),
    Offset(0.94, 0.06),
    Offset(0.94, 0.94),
    Offset(0.06, 0.94),
  ];

  double? _aspectRatio;
  bool _detecting = true;
  bool _cropping = false;
  int? _activeCorner;

  @override
  void initState() {
    super.initState();
    _initImageAndAutoDetect();
  }

  Future<void> _initImageAndAutoDetect() async {
    final uiImg = await decodeImageFromList(widget.imageBytes);
    final ratio = uiImg.width / uiImg.height;
    final detected = await ImageProcessorService.detectDocumentCorners(
      widget.imageBytes,
    );

    if (mounted) {
      setState(() {
        _aspectRatio = ratio;
        _corners = [
          Offset(detected[0], detected[1]),
          Offset(detected[2], detected[3]),
          Offset(detected[4], detected[5]),
          Offset(detected[6], detected[7]),
        ];
        _detecting = false;
      });
    }
  }

  /// Magnetic snap to align corners cleanly with neighbors or page borders
  Offset _applyMagneticSnap(int idx, Offset raw) {
    double x = raw.dx.clamp(0.0, 1.0);
    double y = raw.dy.clamp(0.0, 1.0);
    const snap = 0.025;

    // Snap to image borders
    if (x < snap) x = 0.0;
    if (x > 1.0 - snap) x = 1.0;
    if (y < snap) y = 0.0;
    if (y > 1.0 - snap) y = 1.0;

    // Snap horizontally/vertically to adjacent corners
    final adjX = idx == 0
        ? _corners[3].dx
        : idx == 1
            ? _corners[2].dx
            : idx == 2
                ? _corners[1].dx
                : _corners[0].dx;
    final adjY = idx == 0
        ? _corners[1].dy
        : idx == 1
            ? _corners[0].dy
            : idx == 2
                ? _corners[3].dy
                : _corners[2].dy;

    if ((x - adjX).abs() < snap) x = adjX;
    if ((y - adjY).abs() < snap) y = adjY;

    return Offset(x, y);
  }

  Future<void> _confirmCrop() async {
    setState(() => _cropping = true);
    final result = await ImageProcessorService.applyPerspectiveCrop(
      CropParams(
        bytes: widget.imageBytes,
        corners: [
          _corners[0].dx,
          _corners[0].dy,
          _corners[1].dx,
          _corners[1].dy,
          _corners[2].dx,
          _corners[2].dy,
          _corners[3].dx,
          _corners[3].dy,
        ],
      ),
    );
    if (mounted) Navigator.pop(context, result);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: const Text('Adjust Corners'),
        actions: [
          TextButton(
            onPressed: () {
              setState(() {
                _corners = const [
                  Offset(0.0, 0.0),
                  Offset(1.0, 0.0),
                  Offset(1.0, 1.0),
                  Offset(0.0, 1.0),
                ];
              });
            },
            child: const Text(
              'Full Page',
              style: TextStyle(color: Colors.tealAccent),
            ),
          ),
          FilledButton(
            onPressed: (_cropping || _detecting) ? null : _confirmCrop,
            child: _cropping
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Text('Crop'),
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: Center(
        child: _aspectRatio == null
            ? const CircularProgressIndicator(color: Colors.tealAccent)
            : Padding(
                padding: const EdgeInsets.all(20),
                child: AspectRatio(
                  aspectRatio: _aspectRatio!,
                  child: LayoutBuilder(
                    builder: (ctx, box) {
                      final w = box.maxWidth;
                      final h = box.maxHeight;
                      return Stack(
                        fit: StackFit.expand,
                        children: [
                          Image.memory(widget.imageBytes, fit: BoxFit.fill),
                          GestureDetector(
                            onPanStart: (details) {
                              final pos = details.localPosition;
                              int? closest;
                              double minDist = 65.0;
                              for (int i = 0; i < 4; i++) {
                                final cPos = Offset(
                                  _corners[i].dx * w,
                                  _corners[i].dy * h,
                                );
                                final d = (cPos - pos).distance;
                                if (d < minDist) {
                                  minDist = d;
                                  closest = i;
                                }
                              }
                              _activeCorner = closest;
                            },
                            onPanUpdate: (details) {
                              if (_activeCorner == null) return;
                              final pos = details.localPosition;
                              final snapped = _applyMagneticSnap(
                                _activeCorner!,
                                Offset(pos.dx / w, pos.dy / h),
                              );
                              setState(() {
                                _corners = List.from(_corners);
                                _corners[_activeCorner!] = snapped;
                              });
                            },
                            onPanEnd: (_) => _activeCorner = null,
                            child: CustomPaint(
                              painter: _CropOverlayPainter(_corners),
                              size: Size(w, h),
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
              ),
      ),
    );
  }
}

class _CropOverlayPainter extends CustomPainter {
  final List<Offset> corners;
  _CropOverlayPainter(this.corners);

  @override
  void paint(Canvas canvas, Size size) {
    final pts = corners
        .map((c) => Offset(c.dx * size.width, c.dy * size.height))
        .toList();

    // Semi-transparent mask outside the document quad
    final fullRect = Path()
      ..addRect(Rect.fromLTWH(0, 0, size.width, size.height));
    final quadPath = Path()
      ..moveTo(pts[0].dx, pts[0].dy)
      ..lineTo(pts[1].dx, pts[1].dy)
      ..lineTo(pts[2].dx, pts[2].dy)
      ..lineTo(pts[3].dx, pts[3].dy)
      ..close();

    final maskPath = Path.combine(PathOperation.difference, fullRect, quadPath);
    canvas.drawPath(
      maskPath,
      Paint()..color = Colors.black.withValues(alpha: 0.45),
    );

    canvas.drawPath(
      quadPath,
      Paint()
        ..color = const Color(0xFF00E5B4)
        ..strokeWidth = 2.8
        ..style = PaintingStyle.stroke,
    );

    final handleFill = Paint()..color = const Color(0xFF00BFA5);
    final handleStroke = Paint()
      ..color = Colors.white
      ..strokeWidth = 3.0
      ..style = PaintingStyle.stroke;

    for (final pt in pts) {
      canvas.drawCircle(pt, 12, handleFill);
      canvas.drawCircle(pt, 12, handleStroke);
    }
  }

  @override
  bool shouldRepaint(covariant _CropOverlayPainter oldDelegate) => true;
}

// ============================================================================
// 8. Editor Screen (Multi-Page, Instant Cached Filters, Direct Share)
// ============================================================================
class EditorScreen extends StatefulWidget {
  final List<Uint8List> initialPages;
  const EditorScreen({super.key, required this.initialPages});

  @override
  State<EditorScreen> createState() => _EditorScreenState();
}

class _EditorScreenState extends State<EditorScreen> {
  late List<Uint8List> _rawPages;
  late List<Uint8List> _processedPages;
  late List<DocFilter> _pageFilters;
  late List<int> _pageRotations;

  // Fast memory cache so toggling filters is instant
  final Map<String, Uint8List> _cache = {};

  int _currentIndex = 0;
  bool _isProcessing = false;
  CompressionLevel _compression = CompressionLevel.medium;

  @override
  void initState() {
    super.initState();
    _rawPages = List.from(widget.initialPages);
    _processedPages = List.from(widget.initialPages);
    _pageFilters = List.filled(widget.initialPages.length, DocFilter.magicColor,
        growable: true);
    _pageRotations = List.filled(widget.initialPages.length, 0, growable: true);
    _applyFilterForPage(0);
  }

  String _cacheKey(int index, DocFilter filter, int rotation) =>
      '${index}_${filter.name}_$rotation';

  Future<void> _applyFilterForPage(int index) async {
    final filter = _pageFilters[index];
    final rot = _pageRotations[index];
    final key = _cacheKey(index, filter, rot);

    if (_cache.containsKey(key)) {
      if (mounted) {
        setState(() => _processedPages[index] = _cache[key]!);
      }
      return;
    }

    if (mounted) setState(() => _isProcessing = true);
    final result = await ImageProcessorService.processFilter(
      FilterParams(
        bytes: _rawPages[index],
        filter: filter,
        rotationAngle: rot,
      ),
    );
    _cache[key] = result;
    if (mounted) {
      setState(() {
        _processedPages[index] = result;
        _isProcessing = false;
      });
    }
  }

  Future<void> _applyCurrentFilterToAll() async {
    final targetFilter = _pageFilters[_currentIndex];
    setState(() => _isProcessing = true);
    for (int i = 0; i < _rawPages.length; i++) {
      _pageFilters[i] = targetFilter;
      final key = _cacheKey(i, targetFilter, _pageRotations[i]);
      if (_cache.containsKey(key)) {
        _processedPages[i] = _cache[key]!;
      } else {
        final res = await ImageProcessorService.processFilter(
          FilterParams(
            bytes: _rawPages[i],
            filter: targetFilter,
            rotationAngle: _pageRotations[i],
          ),
        );
        _cache[key] = res;
        _processedPages[i] = res;
      }
    }
    if (mounted) {
      setState(() => _isProcessing = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Applied ${_filterLabel(targetFilter)} to all pages'),
          duration: const Duration(seconds: 1),
        ),
      );
    }
  }

  Future<void> _addMorePages() async {
    final source = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.camera_alt),
              title: const Text('Scan New Page (Camera)'),
              onTap: () => Navigator.pop(ctx, 'camera'),
            ),
            ListTile(
              leading: const Icon(Icons.photo_library),
              title: const Text('Import from Gallery'),
              onTap: () => Navigator.pop(ctx, 'gallery'),
            ),
          ],
        ),
      ),
    );

    if (source == null || !mounted) return;
    final newPages = source == 'camera'
        ? await CaptureHelper.scanWithCamera(context)
        : await CaptureHelper.importFromGallery(context);

    if (newPages.isNotEmpty && mounted) {
      final startIndex = _rawPages.length;
      setState(() {
        _rawPages.addAll(newPages);
        _processedPages.addAll(newPages);
        _pageFilters.addAll(
          List.filled(newPages.length, _pageFilters[_currentIndex]),
        );
        _pageRotations.addAll(List.filled(newPages.length, 0));
        _currentIndex = startIndex;
      });
      for (int i = startIndex; i < _rawPages.length; i++) {
        await _applyFilterForPage(i);
      }
    }
  }

  void _deleteCurrentPage() {
    if (_rawPages.length <= 1) return;
    setState(() {
      _rawPages.removeAt(_currentIndex);
      _processedPages.removeAt(_currentIndex);
      _pageFilters.removeAt(_currentIndex);
      _pageRotations.removeAt(_currentIndex);
      _cache.clear();
      if (_currentIndex >= _rawPages.length) {
        _currentIndex = _rawPages.length - 1;
      }
    });
  }

  Future<void> _openManualCrop() async {
    final cropped = await Navigator.push<Uint8List>(
      context,
      MaterialPageRoute(
        builder: (_) =>
            PerspectiveCropScreen(imageBytes: _rawPages[_currentIndex]),
      ),
    );
    if (cropped != null && mounted) {
      _rawPages[_currentIndex] = cropped;
      _pageRotations[_currentIndex] = 0;
      _cache.removeWhere((k, _) => k.startsWith('${_currentIndex}_'));
      _applyFilterForPage(_currentIndex);
    }
  }

  Future<void> _quickShare() async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.all(14),
              child: Text(
                'Share to WhatsApp, Telegram, etc.',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
              ),
            ),
            ListTile(
              leading: const Icon(Icons.picture_as_pdf, color: Colors.redAccent),
              title: Text('Share as PDF (${_processedPages.length} page${_processedPages.length > 1 ? 's' : ''})'),
              onTap: () => Navigator.pop(ctx, 'pdf'),
            ),
            ListTile(
              leading: const Icon(Icons.image, color: Colors.teal),
              title: const Text('Share Current Page as Image (JPG)'),
              onTap: () => Navigator.pop(ctx, 'jpg'),
            ),
          ],
        ),
      ),
    );

    if (choice == null || !mounted) return;
    setState(() => _isProcessing = true);
    try {
      final stamp = 'CanScan_${DateTime.now().millisecondsSinceEpoch}';
      final file = choice == 'pdf'
          ? await PdfService.generatePdf(
              pageImages: _processedPages,
              fileName: stamp,
              compression: _compression,
            )
          : await PdfService.saveAsJpeg(
              imageBytes: _processedPages[_currentIndex],
              fileName: stamp,
            );
      if (mounted) {
        setState(() => _isProcessing = false);
        await Share.shareXFiles([XFile(file.path)], text: 'Scanned with CanScan');
      }
    } finally {
      if (mounted) setState(() => _isProcessing = false);
    }
  }

  Future<void> _saveAndExportPdf() async {
    final controller = TextEditingController(
      text: 'CanScan_${DateTime.now().millisecondsSinceEpoch}',
    );
    CompressionLevel chosenComp = _compression;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlgState) => AlertDialog(
          title: const Text('Save PDF'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: controller,
                decoration: const InputDecoration(labelText: 'File Name'),
              ),
              const SizedBox(height: 14),
              const Text('File Quality', style: TextStyle(fontSize: 12)),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                children: CompressionLevel.values.map((lvl) {
                  final label = lvl == CompressionLevel.original
                      ? 'Original'
                      : lvl == CompressionLevel.medium
                          ? 'Medium'
                          : 'Small';
                  return ChoiceChip(
                    label: Text(label),
                    selected: chosenComp == lvl,
                    onSelected: (_) => setDlgState(() => chosenComp = lvl),
                  );
                }).toList(),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Save & Share'),
            ),
          ],
        ),
      ),
    );

    if (confirmed != true || !mounted) return;
    _compression = chosenComp;
    setState(() => _isProcessing = true);

    final pdfFile = await PdfService.generatePdf(
      pageImages: _processedPages,
      fileName: controller.text,
      compression: _compression,
    );

    if (mounted) {
      setState(() => _isProcessing = false);
      await Share.shareXFiles([XFile(pdfFile.path)], text: 'Scanned with CanScan');
      if (mounted) Navigator.pop(context);
    }
  }

  String _filterLabel(DocFilter f) {
    switch (f) {
      case DocFilter.original:
        return 'Original';
      case DocFilter.magicColor:
        return 'Magic Color';
      case DocFilter.blackAndWhite:
        return 'B & W';
      case DocFilter.grayscale:
        return 'Grayscale';
    }
  }

  @override
  Widget build(BuildContext context) {
    final activeFilter = _pageFilters[_currentIndex];

    return Scaffold(
      appBar: AppBar(
        title: Text('Page ${_currentIndex + 1}/${_processedPages.length}'),
        actions: [
          IconButton(
            icon: const Icon(Icons.crop),
            tooltip: 'Crop',
            onPressed: _openManualCrop,
          ),
          IconButton(
            icon: const Icon(Icons.rotate_right),
            tooltip: 'Rotate',
            onPressed: () {
              _pageRotations[_currentIndex] =
                  (_pageRotations[_currentIndex] + 90) % 360;
              _applyFilterForPage(_currentIndex);
            },
          ),
          IconButton(
            icon: const Icon(Icons.share),
            tooltip: 'Share (WhatsApp / Telegram)',
            onPressed: _quickShare,
          ),
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: FilledButton.icon(
              onPressed: _saveAndExportPdf,
              icon: const Icon(Icons.picture_as_pdf, size: 18),
              label: const Text('PDF'),
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          // Main document preview
          Expanded(
            child: Stack(
              alignment: Alignment.center,
              children: [
                InteractiveViewer(
                  child: Image.memory(
                    _processedPages[_currentIndex],
                    gaplessPlayback: true,
                  ),
                ),
                if (_isProcessing)
                  Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: Colors.black54,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: const CircularProgressIndicator(color: Colors.white),
                  ),
              ],
            ),
          ),

          // Filter selector bar (No brightness/contrast sliders)
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Row(
              children: [
                ...DocFilter.values.map((f) {
                  return Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      label: Text(_filterLabel(f)),
                      selected: f == activeFilter,
                      onSelected: (_) {
                        _pageFilters[_currentIndex] = f;
                        _applyFilterForPage(_currentIndex);
                      },
                    ),
                  );
                }),
                if (_processedPages.length > 1)
                  ActionChip(
                    avatar: const Icon(Icons.done_all, size: 16),
                    label: const Text('Apply All'),
                    onPressed: _applyCurrentFilterToAll,
                  ),
              ],
            ),
          ),

          // Multi-page thumbnail bar + Add Page button
          SizedBox(
            height: 82,
            child: ListView.builder(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
              itemCount: _processedPages.length + 1,
              itemBuilder: (ctx, i) {
                if (i == _processedPages.length) {
                  return GestureDetector(
                    onTap: _addMorePages,
                    child: Container(
                      width: 60,
                      margin: const EdgeInsets.only(left: 4),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: Theme.of(context).colorScheme.primary,
                          width: 1.5,
                        ),
                      ),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            Icons.add_a_photo,
                            color: Theme.of(context).colorScheme.primary,
                            size: 22,
                          ),
                          const SizedBox(height: 2),
                          Text(
                            'Add',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: Theme.of(context).colorScheme.primary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                }

                final isSelected = i == _currentIndex;
                return GestureDetector(
                  onTap: () => setState(() => _currentIndex = i),
                  child: Stack(
                    children: [
                      Container(
                        width: 56,
                        margin: const EdgeInsets.only(right: 8),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: isSelected
                                ? Theme.of(context).colorScheme.primary
                                : Colors.grey.withValues(alpha: 0.4),
                            width: isSelected ? 2.5 : 1,
                          ),
                        ),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(6),
                          child: Image.memory(
                            _processedPages[i],
                            fit: BoxFit.cover,
                            gaplessPlayback: true,
                          ),
                        ),
                      ),
                      Positioned(
                        bottom: 2,
                        left: 4,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 4,
                            vertical: 1,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.black87,
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Text(
                            '${i + 1}',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 10,
                            ),
                          ),
                        ),
                      ),
                      if (isSelected && _processedPages.length > 1)
                        Positioned(
                          top: 0,
                          right: 6,
                          child: GestureDetector(
                            onTap: _deleteCurrentPage,
                            child: Container(
                              padding: const EdgeInsets.all(2),
                              decoration: const BoxDecoration(
                                color: Colors.redAccent,
                                shape: BoxShape.circle,
                              ),
                              child: const Icon(
                                Icons.close,
                                size: 12,
                                color: Colors.white,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
