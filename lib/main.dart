import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:camera/camera.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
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
// 1. Main App & Clean Theme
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
// 2. Document Project Models & Persistent Storage (Re-open & Add Pages Anytime)
// ============================================================================
enum DocFilter { original, magicColor, blackAndWhite, grayscale }

enum CompressionLevel { original, medium, small }

class DocPageItem {
  String rawFile;
  String procFile;
  DocFilter filter;
  int rotation;

  DocPageItem({
    required this.rawFile,
    required this.procFile,
    this.filter = DocFilter.magicColor,
    this.rotation = 0,
  });

  Map<String, dynamic> toJson() => {
        'rawFile': rawFile,
        'procFile': procFile,
        'filter': filter.name,
        'rotation': rotation,
      };

  factory DocPageItem.fromJson(Map<String, dynamic> json) => DocPageItem(
        rawFile: json['rawFile'] as String,
        procFile: json['procFile'] as String,
        filter: DocFilter.values.firstWhere(
          (e) => e.name == json['filter'],
          orElse: () => DocFilter.magicColor,
        ),
        rotation: (json['rotation'] as num?)?.toInt() ?? 0,
      );
}

class DocProject {
  final String id;
  String title;
  int updatedAt;
  List<DocPageItem> pages;

  DocProject({
    required this.id,
    required this.title,
    required this.updatedAt,
    required this.pages,
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'updatedAt': updatedAt,
        'pages': pages.map((e) => e.toJson()).toList(),
      };

  factory DocProject.fromJson(Map<String, dynamic> json) => DocProject(
        id: json['id'] as String,
        title: json['title'] as String,
        updatedAt: (json['updatedAt'] as num).toInt(),
        pages: (json['pages'] as List)
            .map((e) => DocPageItem.fromJson(e as Map<String, dynamic>))
            .toList(),
      );
}

class ProjectStorageService {
  static Future<Directory> _rootDir() async {
    final appDir = await getApplicationDocumentsDirectory();
    final dir = Directory('${appDir.path}/canscan_projects');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  static Future<Directory> projectDir(String id) async {
    final root = await _rootDir();
    final dir = Directory('${root.path}/$id');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  static Future<List<DocProject>> loadAllProjects() async {
    final root = await _rootDir();
    final projects = <DocProject>[];
    for (final entity in root.listSync()) {
      if (entity is Directory) {
        final metaFile = File('${entity.path}/meta.json');
        if (await metaFile.exists()) {
          try {
            final data = jsonDecode(await metaFile.readAsString());
            final proj = DocProject.fromJson(data as Map<String, dynamic>);
            if (proj.pages.isNotEmpty) projects.add(proj);
          } catch (_) {}
        }
      }
    }
    projects.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return projects;
  }

  static Future<void> saveMeta(DocProject project) async {
    project.updatedAt = DateTime.now().millisecondsSinceEpoch;
    final dir = await projectDir(project.id);
    final metaFile = File('${dir.path}/meta.json');
    await metaFile.writeAsString(jsonEncode(project.toJson()));
  }

  static Future<DocProject> createNewProject(List<Uint8List> rawPages) async {
    final now = DateTime.now();
    final id = 'doc_${now.millisecondsSinceEpoch}';
    final title =
        'CanScan ${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')} ${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';

    final dir = await projectDir(id);
    final items = <DocPageItem>[];

    for (int i = 0; i < rawPages.length; i++) {
      final stamp = '${now.millisecondsSinceEpoch}_$i';
      final rawName = 'raw_$stamp.jpg';
      final procName = 'proc_$stamp.jpg';
      await File('${dir.path}/$rawName').writeAsBytes(rawPages[i]);
      final processed = await ImageProcessorService.processFilter(
        FilterParams(bytes: rawPages[i], filter: DocFilter.magicColor),
      );
      await File('${dir.path}/$procName').writeAsBytes(processed);
      items.add(DocPageItem(
        rawFile: rawName,
        procFile: procName,
        filter: DocFilter.magicColor,
      ));
    }

    final project = DocProject(
      id: id,
      title: title,
      updatedAt: now.millisecondsSinceEpoch,
      pages: items,
    );
    await saveMeta(project);
    return project;
  }

  static Future<void> appendPagesToProject(
    DocProject project,
    List<Uint8List> newRawPages,
    DocFilter defaultFilter,
  ) async {
    final dir = await projectDir(project.id);
    final now = DateTime.now().millisecondsSinceEpoch;

    for (int i = 0; i < newRawPages.length; i++) {
      final stamp = '${now}_$i';
      final rawName = 'raw_$stamp.jpg';
      final procName = 'proc_$stamp.jpg';
      await File('${dir.path}/$rawName').writeAsBytes(newRawPages[i]);
      final processed = await ImageProcessorService.processFilter(
        FilterParams(bytes: newRawPages[i], filter: defaultFilter),
      );
      await File('${dir.path}/$procName').writeAsBytes(processed);
      project.pages.add(DocPageItem(
        rawFile: rawName,
        procFile: procName,
        filter: defaultFilter,
      ));
    }
    await saveMeta(project);
  }

  static Future<File> getPageFile(String projectId, String fileName) async {
    final dir = await projectDir(projectId);
    return File('${dir.path}/$fileName');
  }

  static Future<void> deleteProject(String id) async {
    final dir = await projectDir(id);
    if (await dir.exists()) await dir.delete(recursive: true);
  }

  static Future<File> exportProjectPdf(
    DocProject project, {
    CompressionLevel compression = CompressionLevel.medium,
  }) async {
    final dir = await projectDir(project.id);
    final pageBytes = <Uint8List>[];
    for (final page in project.pages) {
      final f = File('${dir.path}/${page.procFile}');
      if (await f.exists()) {
        pageBytes.add(await f.readAsBytes());
      }
    }

    final pdf = pw.Document();
    final quality = compression == CompressionLevel.original
        ? 92
        : compression == CompressionLevel.medium
            ? 72
            : 45;

    for (final rawBytes in pageBytes) {
      Uint8List finalBytes = rawBytes;
      if (compression != CompressionLevel.original) {
        final decoded = img.decodeImage(rawBytes);
        if (decoded != null) {
          final resized =
              compression == CompressionLevel.small && decoded.width > 950
                  ? img.copyResize(decoded, width: 950)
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
          build: (_) => pw.Center(child: pw.Image(image, fit: pw.BoxFit.contain)),
        ),
      );
    }

    final exportDir = await getTemporaryDirectory();
    final safeName = project.title.replaceAll(RegExp(r'[^\w\s-]'), '').trim();
    final fileName = safeName.isEmpty ? project.id : safeName;
    final outFile = File('${exportDir.path}/$fileName.pdf');
    await outFile.writeAsBytes(await pdf.save());
    return outFile;
  }
}

// ============================================================================
// 3. Ultra-Fast Offline Image Processing Engine (Isolate + LUT)
// ============================================================================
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
  final List<double> corners;

  CropParams({required this.bytes, required this.corners});
}

class ImageProcessorService {
  /// Fix EXIF rotation + cap at crisp 1400px for super-fast processing
  static Future<Uint8List> prepareCapture(Uint8List rawBytes) async {
    return compute(_prepareIsolate, rawBytes);
  }

  static Uint8List _prepareIsolate(Uint8List rawBytes) {
    img.Image? decoded = img.decodeImage(rawBytes);
    if (decoded == null) return rawBytes;

    decoded = img.bakeOrientation(decoded);
    const maxDim = 1400;
    if (decoded.width > maxDim || decoded.height > maxDim) {
      decoded = decoded.width >= decoded.height
          ? img.copyResize(decoded, width: maxDim)
          : img.copyResize(decoded, height: maxDim);
    }
    return Uint8List.fromList(img.encodeJpg(decoded, quality: 90));
  }

  /// Fast offline 4-corner magnetic edge detection (~35ms)
  static Future<List<double>> detectDocumentCorners(Uint8List bytes) async {
    return compute(_detectCornersIsolate, bytes);
  }

  static List<double> _detectCornersIsolate(Uint8List bytes) {
    const fallback = [0.06, 0.06, 0.94, 0.06, 0.94, 0.94, 0.06, 0.94];
    final decoded = img.decodeImage(bytes);
    if (decoded == null) return fallback;

    final small = decoded.width >= decoded.height
        ? img.copyResize(decoded, width: 200)
        : img.copyResize(decoded, height: 200);
    final w = small.width;
    final h = small.height;

    final gray = Float32List(w * h);
    for (int y = 0; y < h; y++) {
      for (int x = 0; x < w; x++) {
        final p = small.getPixel(x, y);
        gray[y * w + x] = 0.299 * p.r + 0.587 * p.g + 0.114 * p.b;
      }
    }

    final grad = Float32List(w * h);
    double sumGrad = 0;
    int count = 0;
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

    final threshold = math.max(26.0, (sumGrad / math.max(1, count)) * 2.1);
    final edgePts = <math.Point<int>>[];
    for (int y = 4; y < h - 4; y++) {
      for (int x = 4; x < w - 4; x++) {
        if (grad[y * w + x] > threshold) {
          edgePts.add(math.Point(x, y));
        }
      }
    }

    if (edgePts.length < 35) return fallback;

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

    final widthFrac = ((trX - tlX) + (brX - blX)) / 2;
    final heightFrac = ((blY - tlY) + (brY - trY)) / 2;
    if (widthFrac < 0.28 || heightFrac < 0.28) return fallback;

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
        .clamp(200, 1400);
    final outH = math
        .max(dist(tlX, tlY, blX, blY), dist(trX, trY, brX, brY))
        .round()
        .clamp(200, 1900);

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
        // Fast histogram-based auto-levels LUT + crisp paper whitening
        final hist = Int32List(256);
        int samples = 0;
        for (int y = 0; y < image.height; y += 4) {
          for (int x = 0; x < image.width; x += 4) {
            final px = image.getPixel(x, y);
            final lum = ((px.r * 77 + px.g * 150 + px.b * 29) >> 8).clamp(0, 255);
            hist[lum]++;
            samples++;
          }
        }

        final lowCut = (samples * 0.04).round();
        final highCut = (samples * 0.82).round();
        int acc = 0;
        int blackPt = 18;
        int whitePt = 220;
        for (int i = 0; i < 256; i++) {
          acc += hist[i];
          if (acc <= lowCut) blackPt = i;
          if (acc <= highCut) whitePt = i;
        }
        blackPt = blackPt.clamp(8, 70);
        whitePt = whitePt.clamp(150, 235);
        if (whitePt - blackPt < 40) {
          blackPt = 18;
          whitePt = 220;
        }

        // Precompute 256-entry lookup table for ultra-fast pixel mapping
        final lut = Uint8List(256);
        final scale = 255.0 / (whitePt - blackPt);
        for (int i = 0; i < 256; i++) {
          lut[i] = ((i - blackPt) * scale).clamp(0.0, 255.0).round();
        }

        for (final px in image) {
          int r = lut[px.r.toInt().clamp(0, 255)];
          int g = lut[px.g.toInt().clamp(0, 255)];
          int b = lut[px.b.toInt().clamp(0, 255)];

          final lum = (r * 77 + g * 150 + b * 29) >> 8;
          final maxC = r > g ? (r > b ? r : b) : (g > b ? g : b);
          final minC = r < g ? (r < b ? r : b) : (g < b ? g : b);

          if (lum > 198 && (maxC - minC) < 46) {
            px.r = 255;
            px.g = 255;
            px.b = 255;
          } else {
            px.r = (lum + (((r - lum) * 320) >> 8)).clamp(0, 255);
            px.g = (lum + (((g - lum) * 320) >> 8)).clamp(0, 255);
            px.b = (lum + (((b - lum) * 320) >> 8)).clamp(0, 255);
          }
        }
        break;

      case DocFilter.grayscale:
        final lut = Uint8List(256);
        for (int i = 0; i < 256; i++) {
          lut[i] = ((i - 22) * 1.25).clamp(0.0, 255.0).round();
        }
        for (final px in image) {
          final lum = ((px.r * 77 + px.g * 150 + px.b * 29) >> 8).clamp(0, 255);
          final v = lut[lum];
          px.r = v;
          px.g = v;
          px.b = v;
        }
        break;

      case DocFilter.blackAndWhite:
        for (final px in image) {
          final lum = (px.r * 77 + px.g * 150 + px.b * 29) >> 8;
          final v = lum > 142 ? 255 : 0;
          px.r = v;
          px.g = v;
          px.b = v;
        }
        break;
    }

    return Uint8List.fromList(img.encodeJpg(image, quality: 88));
  }
}

// ============================================================================
// 4. Clean In-App Updater (Shows ONLY Version Name — Zero GitHub Details)
// ============================================================================
class AppUpdaterService {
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
          builder: (ctx) => _CleanUpdateDialog(
            latestVersion: latestTag,
            currentVersion: currentVersion,
            apkUrl: apkAsset['browser_download_url'],
          ),
        );
      } else if (showNoUpdateMsg && context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('$kAppName is up to date (v$currentVersion)')),
        );
      }
    } catch (_) {
      if (showNoUpdateMsg && context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Please connect to the internet to check for updates.'),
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

class _CleanUpdateDialog extends StatefulWidget {
  final String latestVersion;
  final String currentVersion;
  final String apkUrl;

  const _CleanUpdateDialog({
    required this.latestVersion,
    required this.currentVersion,
    required this.apkUrl,
  });

  @override
  State<_CleanUpdateDialog> createState() => _CleanUpdateDialogState();
}

class _CleanUpdateDialogState extends State<_CleanUpdateDialog> {
  bool _downloading = false;
  double _progress = 0;

  Future<void> _startDownload() async {
    setState(() => _downloading = true);
    try {
      final tempDir = await getTemporaryDirectory();
      final savePath = '${tempDir.path}/CanScan_v${widget.latestVersion}.apk';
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
    } catch (_) {
      if (mounted) {
        setState(() => _downloading = false);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Update download failed. Please try again.')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      title: const Row(
        children: [
          Icon(Icons.system_update, color: Color(0xFF00897B)),
          SizedBox(width: 10),
          Text('Update Available'),
        ],
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '$kAppName v${widget.latestVersion} is ready to install.',
            style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w500),
          ),
          const SizedBox(height: 6),
          Text(
            'Installed version: v${widget.currentVersion}',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          if (_downloading) ...[
            const SizedBox(height: 18),
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: LinearProgressIndicator(value: _progress, minHeight: 8),
            ),
            const SizedBox(height: 8),
            Text('Downloading... ${(_progress * 100).toStringAsFixed(0)}%'),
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
// 5. Dedicated Built-in CanScan Camera (Instant Direct-to-Crop + Batch Mode)
// ============================================================================
class DedicatedCameraScreen extends StatefulWidget {
  const DedicatedCameraScreen({super.key});

  @override
  State<DedicatedCameraScreen> createState() => _DedicatedCameraScreenState();
}

class _DedicatedCameraScreenState extends State<DedicatedCameraScreen>
    with WidgetsBindingObserver {
  CameraController? _controller;
  bool _initialized = false;
  bool _capturing = false;
  bool _showGrid = true;
  bool _batchMode = false;
  FlashMode _flashMode = FlashMode.off;

  final List<Uint8List> _batchPages = [];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initCamera();
  }

  Future<void> _initCamera() async {
    try {
      final cameras = await availableCameras();
      if (cameras.isEmpty) {
        if (mounted) Navigator.pop(context);
        return;
      }
      final backCam = cameras.firstWhere(
        (c) => c.lensDirection == CameraLensDirection.back,
        orElse: () => cameras.first,
      );

      final ctrl = CameraController(
        backCam,
        ResolutionPreset.veryHigh,
        enableAudio: false,
        imageFormatGroup: ImageFormatGroup.jpeg,
      );
      await ctrl.initialize();
      await ctrl.setFlashMode(_flashMode);

      if (mounted) {
        setState(() {
          _controller = ctrl;
          _initialized = true;
        });
      } else {
        ctrl.dispose();
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Camera permission is required to scan.')),
        );
        Navigator.pop(context);
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _controller?.dispose();
    super.dispose();
  }

  Future<void> _toggleFlash() async {
    if (_controller == null) return;
    final next = _flashMode == FlashMode.off
        ? FlashMode.auto
        : _flashMode == FlashMode.auto
            ? FlashMode.torch
            : FlashMode.off;
    await _controller!.setFlashMode(next);
    setState(() => _flashMode = next);
  }

  Future<void> _capturePhoto() async {
    if (_controller == null || !_controller!.value.isInitialized || _capturing) {
      return;
    }
    setState(() => _capturing = true);
    try {
      final shot = await _controller!.takePicture();
      final prepared = await ImageProcessorService.prepareCapture(
        await shot.readAsBytes(),
      );

      if (!mounted) return;

      if (_batchMode) {
        // Batch mode: instant auto-crop silently or keep raw and continue snapping
        final corners = await ImageProcessorService.detectDocumentCorners(prepared);
        final autoCropped = await ImageProcessorService.applyPerspectiveCrop(
          CropParams(bytes: prepared, corners: corners),
        );
        if (mounted) {
          setState(() {
            _batchPages.add(autoCropped);
            _capturing = false;
          });
        }
      } else {
        // Single mode: go DIRECTLY to 4-corner magnetic crop (no OK click!)
        setState(() => _capturing = false);
        final cropped = await Navigator.push<Uint8List>(
          context,
          MaterialPageRoute(
            builder: (_) => PerspectiveCropScreen(imageBytes: prepared),
          ),
        );
        if (cropped != null && mounted) {
          Navigator.pop(context, [cropped]);
        }
      }
    } catch (_) {
      if (mounted) setState(() => _capturing = false);
    }
  }

  Future<void> _pickFromGallery() async {
    final picker = ImagePicker();
    final picked = await picker.pickMultiImage(imageQuality: 92);
    if (picked.isEmpty || !mounted) return;

    if (picked.length == 1) {
      final prepared = await ImageProcessorService.prepareCapture(
        await picked.first.readAsBytes(),
      );
      if (!mounted) return;
      final cropped = await Navigator.push<Uint8List>(
        context,
        MaterialPageRoute(
          builder: (_) => PerspectiveCropScreen(imageBytes: prepared),
        ),
      );
      if (cropped != null && mounted) {
        Navigator.pop(context, [cropped]);
      }
    } else {
      final list = <Uint8List>[];
      for (final x in picked) {
        list.add(await ImageProcessorService.prepareCapture(await x.readAsBytes()));
      }
      if (mounted) Navigator.pop(context, list);
    }
  }

  IconData _flashIcon() {
    switch (_flashMode) {
      case FlashMode.auto:
        return Icons.flash_auto;
      case FlashMode.torch:
        return Icons.flash_on;
      default:
        return Icons.flash_off;
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Column(
          children: [
            // Top bar: Close, Flash, Grid
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  IconButton(
                    icon: const Icon(Icons.close, color: Colors.white),
                    onPressed: () => Navigator.pop(context),
                  ),
                  Row(
                    children: [
                      IconButton(
                        icon: Icon(_flashIcon(), color: Colors.white),
                        tooltip: 'Flash',
                        onPressed: _toggleFlash,
                      ),
                      IconButton(
                        icon: Icon(
                          _showGrid ? Icons.grid_on : Icons.grid_off,
                          color: _showGrid ? const Color(0xFF00E5B4) : Colors.white,
                        ),
                        tooltip: 'Grid Lines',
                        onPressed: () => setState(() => _showGrid = !_showGrid),
                      ),
                    ],
                  ),
                ],
              ),
            ),

            // Live Camera Viewfinder
            Expanded(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(16),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    if (_initialized && _controller != null)
                      CameraPreview(_controller!)
                    else
                      const Center(
                        child: CircularProgressIndicator(color: Color(0xFF00E5B4)),
                      ),
                    if (_showGrid)
                      IgnorePointer(
                        child: CustomPaint(painter: _CameraGridPainter()),
                      ),
                    if (_capturing)
                      Container(
                        color: Colors.black38,
                        child: const Center(
                          child: CircularProgressIndicator(color: Colors.white),
                        ),
                      ),
                  ],
                ),
              ),
            ),

            // Single / Batch mode selector
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  _modeChip('Single', !_batchMode, () {
                    setState(() => _batchMode = false);
                  }),
                  const SizedBox(width: 12),
                  _modeChip('Batch (Multi-Page)', _batchMode, () {
                    setState(() => _batchMode = true);
                  }),
                ],
              ),
            ),

            // Bottom Shutter Controls
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 18),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  // Gallery Shortcut
                  IconButton(
                    icon: const Icon(Icons.photo_library_outlined,
                        color: Colors.white, size: 30),
                    onPressed: _pickFromGallery,
                  ),

                  // Big Shutter Button
                  GestureDetector(
                    onTap: _capturePhoto,
                    child: Container(
                      width: 74,
                      height: 74,
                      padding: const EdgeInsets.all(4),
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(color: Colors.white, width: 4),
                      ),
                      child: Container(
                        decoration: const BoxDecoration(
                          shape: BoxShape.circle,
                          color: Color(0xFF00BFA5),
                        ),
                      ),
                    ),
                  ),

                  // Batch Done Button or Spacer
                  if (_batchPages.isNotEmpty)
                    FilledButton(
                      onPressed: () => Navigator.pop(context, _batchPages),
                      style: FilledButton.styleFrom(
                        backgroundColor: const Color(0xFF00BFA5),
                        padding: const EdgeInsets.symmetric(horizontal: 14),
                      ),
                      child: Text('Done (${_batchPages.length})'),
                    )
                  else
                    const SizedBox(width: 48),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _modeChip(String label, bool active, VoidCallback onTap) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
        decoration: BoxDecoration(
          color: active ? const Color(0xFF00BFA5) : Colors.white12,
          borderRadius: BorderRadius.circular(20),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: active ? Colors.black : Colors.white70,
            fontWeight: FontWeight.w600,
            fontSize: 13,
          ),
        ),
      ),
    );
  }
}

class _CameraGridPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Colors.white.withValues(alpha: 0.28)
      ..strokeWidth = 1.0;

    canvas.drawLine(
        Offset(size.width / 3, 0), Offset(size.width / 3, size.height), paint);
    canvas.drawLine(Offset(size.width * 2 / 3, 0),
        Offset(size.width * 2 / 3, size.height), paint);
    canvas.drawLine(
        Offset(0, size.height / 3), Offset(size.width, size.height / 3), paint);
    canvas.drawLine(Offset(0, size.height * 2 / 3),
        Offset(size.width, size.height * 2 / 3), paint);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

// ============================================================================
// 6. Home Screen (Clean Document Cards, Re-open Anytime, Direct Share)
// ============================================================================
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  List<DocProject> _projects = [];
  String _searchQuery = '';
  String _appVersion = '';
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _loadAppVersion();
    _loadProjects();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      AppUpdaterService.checkForUpdate(context);
    });
  }

  Future<void> _loadAppVersion() async {
    final info = await PackageInfo.fromPlatform();
    if (mounted) setState(() => _appVersion = 'v${info.version}');
  }

  Future<void> _loadProjects() async {
    imageCache.clear();
    imageCache.clearLiveImages();
    final list = await ProjectStorageService.loadAllProjects();
    if (mounted) {
      setState(() {
        _projects = list;
        _loading = false;
      });
    }
  }

  Future<void> _openCameraScan() async {
    final pages = await Navigator.push<List<Uint8List>>(
      context,
      MaterialPageRoute(builder: (_) => const DedicatedCameraScreen()),
    );
    if (pages != null && pages.isNotEmpty && mounted) {
      final project = await ProjectStorageService.createNewProject(pages);
      if (!mounted) return;
      await Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => EditorScreen(project: project)),
      );
      _loadProjects();
    }
  }

  Future<void> _importFromGallery() async {
    final picker = ImagePicker();
    final picked = await picker.pickMultiImage(imageQuality: 92);
    if (picked.isEmpty || !mounted) return;

    final pages = <Uint8List>[];
    if (picked.length == 1) {
      final prepared = await ImageProcessorService.prepareCapture(
        await picked.first.readAsBytes(),
      );
      if (!mounted) return;
      final cropped = await Navigator.push<Uint8List>(
        context,
        MaterialPageRoute(
          builder: (_) => PerspectiveCropScreen(imageBytes: prepared),
        ),
      );
      if (cropped != null) pages.add(cropped);
    } else {
      for (final x in picked) {
        pages.add(
          await ImageProcessorService.prepareCapture(await x.readAsBytes()),
        );
      }
    }

    if (pages.isNotEmpty && mounted) {
      final project = await ProjectStorageService.createNewProject(pages);
      if (!mounted) return;
      await Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => EditorScreen(project: project)),
      );
      _loadProjects();
    }
  }

  Future<void> _shareProjectPdf(DocProject project) async {
    final pdfFile = await ProjectStorageService.exportProjectPdf(project);
    await Share.shareXFiles([XFile(pdfFile.path)], text: project.title);
  }

  Future<void> _renameProject(DocProject project) async {
    final controller = TextEditingController(text: project.title);
    final newName = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Rename Document'),
        content: TextField(
          controller: controller,
          decoration: const InputDecoration(labelText: 'Document Name'),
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
      project.title = newName;
      await ProjectStorageService.saveMeta(project);
      _loadProjects();
    }
  }

  Future<void> _deleteProject(DocProject project) async {
    await ProjectStorageService.deleteProject(project.id);
    _loadProjects();
  }

  @override
  Widget build(BuildContext context) {
    final filtered = _projects
        .where((p) => p.title.toLowerCase().contains(_searchQuery.toLowerCase()))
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
              Text(_appVersion, style: Theme.of(context).textTheme.labelSmall),
            ],
          ],
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.system_update_alt),
            tooltip: 'Check for updates',
            onPressed: () => AppUpdaterService.checkForUpdate(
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
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : filtered.isEmpty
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
                          final project = filtered[i];
                          final date = DateTime.fromMillisecondsSinceEpoch(
                              project.updatedAt);
                          final dateStr =
                              '${date.day}/${date.month}/${date.year}';
                          final pageCount = project.pages.length;

                          return Card(
                            elevation: 0,
                            margin: const EdgeInsets.symmetric(vertical: 5),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(14),
                              side: BorderSide(
                                color: Theme.of(context)
                                    .colorScheme
                                    .outlineVariant
                                    .withValues(alpha: 0.45),
                              ),
                            ),
                            child: ListTile(
                              contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 12, vertical: 6),
                              leading: FutureBuilder<File>(
                                future: ProjectStorageService.getPageFile(
                                  project.id,
                                  project.pages.first.procFile,
                                ),
                                builder: (_, snap) {
                                  if (snap.hasData && snap.data!.existsSync()) {
                                    return ClipRRect(
                                      borderRadius: BorderRadius.circular(8),
                                      child: Image.file(
                                        snap.data!,
                                        width: 48,
                                        height: 62,
                                        fit: BoxFit.cover,
                                      ),
                                    );
                                  }
                                  return const SizedBox(
                                    width: 48,
                                    height: 62,
                                    child: Icon(Icons.description),
                                  );
                                },
                              ),
                              title: Text(
                                project.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    fontWeight: FontWeight.w600),
                              ),
                              subtitle: Padding(
                                padding: const EdgeInsets.only(top: 4),
                                child: Text(
                                  '$pageCount ${pageCount == 1 ? 'page' : 'pages'}  •  $dateStr',
                                ),
                              ),
                              onTap: () async {
                                await Navigator.push(
                                  context,
                                  MaterialPageRoute(
                                    builder: (_) =>
                                        EditorScreen(project: project),
                                  ),
                                );
                                _loadProjects();
                              },
                              trailing: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  IconButton(
                                    icon: const Icon(Icons.share_outlined),
                                    tooltip: 'Share PDF',
                                    onPressed: () => _shareProjectPdf(project),
                                  ),
                                  PopupMenuButton<String>(
                                    onSelected: (val) {
                                      if (val == 'rename') {
                                        _renameProject(project);
                                      } else if (val == 'delete') {
                                        _deleteProject(project);
                                      }
                                    },
                                    itemBuilder: (_) => const [
                                      PopupMenuItem(
                                          value: 'rename',
                                          child: Text('Rename')),
                                      PopupMenuItem(
                                          value: 'delete',
                                          child: Text('Delete')),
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
            onPressed: _importFromGallery,
            tooltip: 'Import from Gallery',
            child: const Icon(Icons.photo_library),
          ),
          const SizedBox(height: 12),
          FloatingActionButton.extended(
            heroTag: 'camera',
            onPressed: _openCameraScan,
            icon: const Icon(Icons.camera_alt),
            label: const Text('Scan'),
          ),
        ],
      ),
    );
  }
}

// ============================================================================
// 7. Auto 4-Corner Magnetic Perspective Cropper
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
    _initAndDetect();
  }

  Future<void> _initAndDetect() async {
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

  Offset _applyMagneticSnap(int idx, Offset raw) {
    double x = raw.dx.clamp(0.0, 1.0);
    double y = raw.dy.clamp(0.0, 1.0);
    const snap = 0.028;

    if (x < snap) x = 0.0;
    if (x > 1.0 - snap) x = 1.0;
    if (y < snap) y = 0.0;
    if (y > 1.0 - snap) y = 1.0;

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
        title: const Text('Crop Document'),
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
              'Full',
              style: TextStyle(color: Color(0xFF00E5B4)),
            ),
          ),
          FilledButton(
            onPressed: (_cropping || _detecting) ? null : _confirmCrop,
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFF00BFA5),
              foregroundColor: Colors.black,
            ),
            child: _cropping
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(
                        strokeWidth: 2, color: Colors.black),
                  )
                : const Text('Next', style: TextStyle(fontWeight: FontWeight.bold)),
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: Center(
        child: _aspectRatio == null
            ? const CircularProgressIndicator(color: Color(0xFF00E5B4))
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
                              double minDist = 68.0;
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
        ..strokeWidth = 2.6
        ..style = PaintingStyle.stroke,
    );

    final fill = Paint()..color = const Color(0xFF00BFA5);
    final stroke = Paint()
      ..color = Colors.white
      ..strokeWidth = 3.0
      ..style = PaintingStyle.stroke;

    for (final pt in pts) {
      canvas.drawCircle(pt, 12, fill);
      canvas.drawCircle(pt, 12, stroke);
    }
  }

  @override
  bool shouldRepaint(covariant _CropOverlayPainter oldDelegate) => true;
}

// ============================================================================
// 8. Editor Screen (Auto-Saved Project, Add Pages Anytime, Fast Filters, Share)
// ============================================================================
class EditorScreen extends StatefulWidget {
  final DocProject project;
  const EditorScreen({super.key, required this.project});

  @override
  State<EditorScreen> createState() => _EditorScreenState();
}

class _EditorScreenState extends State<EditorScreen> {
  final List<Uint8List> _procBytes = [];
  final Map<String, Uint8List> _filterCache = {};
  int _currentIndex = 0;
  bool _loading = true;
  bool _busy = false;
  CompressionLevel _compression = CompressionLevel.medium;

  @override
  void initState() {
    super.initState();
    _loadProjectPages();
  }

  Future<void> _loadProjectPages() async {
    _procBytes.clear();
    for (final page in widget.project.pages) {
      final f = await ProjectStorageService.getPageFile(
        widget.project.id,
        page.procFile,
      );
      _procBytes.add(await f.readAsBytes());
    }
    if (mounted) setState(() => _loading = false);
  }

  Future<void> _applyFilter(int index, DocFilter filter) async {
    final page = widget.project.pages[index];
    page.filter = filter;
    final key = '${page.rawFile}_${filter.name}_${page.rotation}';

    Uint8List result;
    if (_filterCache.containsKey(key)) {
      result = _filterCache[key]!;
    } else {
      setState(() => _busy = true);
      final rawFile = await ProjectStorageService.getPageFile(
        widget.project.id,
        page.rawFile,
      );
      result = await ImageProcessorService.processFilter(
        FilterParams(
          bytes: await rawFile.readAsBytes(),
          filter: filter,
          rotationAngle: page.rotation,
        ),
      );
      _filterCache[key] = result;
    }

    final procFile = await ProjectStorageService.getPageFile(
      widget.project.id,
      page.procFile,
    );
    await procFile.writeAsBytes(result);
    await ProjectStorageService.saveMeta(widget.project);

    if (mounted) {
      setState(() {
        _procBytes[index] = result;
        _busy = false;
      });
    }
  }

  Future<void> _rotateCurrent() async {
    final page = widget.project.pages[_currentIndex];
    page.rotation = (page.rotation + 90) % 360;
    await _applyFilter(_currentIndex, page.filter);
  }

  Future<void> _recropCurrent() async {
    final page = widget.project.pages[_currentIndex];
    final rawFile = await ProjectStorageService.getPageFile(
      widget.project.id,
      page.rawFile,
    );
    final rawBytes = await rawFile.readAsBytes();
    if (!mounted) return;

    final cropped = await Navigator.push<Uint8List>(
      context,
      MaterialPageRoute(
        builder: (_) => PerspectiveCropScreen(imageBytes: rawBytes),
      ),
    );
    if (cropped != null && mounted) {
      await rawFile.writeAsBytes(cropped);
      page.rotation = 0;
      _filterCache.removeWhere((k, _) => k.startsWith(page.rawFile));
      await _applyFilter(_currentIndex, page.filter);
    }
  }

  Future<void> _addPages() async {
    final newPages = await Navigator.push<List<Uint8List>>(
      context,
      MaterialPageRoute(builder: (_) => const DedicatedCameraScreen()),
    );
    if (newPages != null && newPages.isNotEmpty && mounted) {
      setState(() => _busy = true);
      final currentFilter = widget.project.pages[_currentIndex].filter;
      await ProjectStorageService.appendPagesToProject(
        widget.project,
        newPages,
        currentFilter,
      );
      await _loadProjectPages();
      if (mounted) {
        setState(() {
          _currentIndex = widget.project.pages.length - 1;
          _busy = false;
        });
      }
    }
  }

  Future<void> _deleteCurrentPage() async {
    if (widget.project.pages.length <= 1) return;
    final page = widget.project.pages.removeAt(_currentIndex);
    _procBytes.removeAt(_currentIndex);

    final rawF = await ProjectStorageService.getPageFile(
        widget.project.id, page.rawFile);
    final procF = await ProjectStorageService.getPageFile(
        widget.project.id, page.procFile);
    if (await rawF.exists()) await rawF.delete();
    if (await procF.exists()) await procF.delete();

    await ProjectStorageService.saveMeta(widget.project);
    if (mounted) {
      setState(() {
        if (_currentIndex >= _procBytes.length) {
          _currentIndex = _procBytes.length - 1;
        }
      });
    }
  }

  Future<void> _renameDocument() async {
    final controller = TextEditingController(text: widget.project.title);
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Rename Document'),
        content: TextField(
          controller: controller,
          decoration: const InputDecoration(labelText: 'Document Name'),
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
    if (name != null && name.isNotEmpty) {
      widget.project.title = name;
      await ProjectStorageService.saveMeta(widget.project);
      if (mounted) setState(() {});
    }
  }

  Future<void> _shareSheet() async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.all(14),
              child: Text(
                'Share Document',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
              ),
            ),
            ListTile(
              leading: const Icon(Icons.picture_as_pdf, color: Colors.redAccent),
              title: Text(
                'Share as PDF (${_procBytes.length} ${_procBytes.length == 1 ? 'page' : 'pages'})',
              ),
              subtitle: const Text('WhatsApp, Telegram, Email & more'),
              onTap: () => Navigator.pop(ctx, 'pdf'),
            ),
            ListTile(
              leading: const Icon(Icons.image, color: Colors.teal),
              title: const Text('Share Current Page as JPG'),
              onTap: () => Navigator.pop(ctx, 'jpg'),
            ),
            ListTile(
              leading: const Icon(Icons.tune),
              title: const Text('PDF Quality Options'),
              subtitle: Text('Current: ${_compression.name.toUpperCase()}'),
              onTap: () => Navigator.pop(ctx, 'quality'),
            ),
          ],
        ),
      ),
    );

    if (choice == null || !mounted) return;
    if (choice == 'quality') {
      await _chooseCompression();
      return;
    }

    setState(() => _busy = true);
    try {
      if (choice == 'pdf') {
        final pdfFile = await ProjectStorageService.exportProjectPdf(
          widget.project,
          compression: _compression,
        );
        if (mounted) {
          setState(() => _busy = false);
          await Share.shareXFiles([XFile(pdfFile.path)],
              text: widget.project.title);
        }
      } else {
        final page = widget.project.pages[_currentIndex];
        final imgFile = await ProjectStorageService.getPageFile(
          widget.project.id,
          page.procFile,
        );
        if (mounted) {
          setState(() => _busy = false);
          await Share.shareXFiles([XFile(imgFile.path)],
              text: widget.project.title);
        }
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _chooseCompression() async {
    final picked = await showDialog<CompressionLevel>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: const Text('PDF File Size'),
        children: [
          SimpleDialogOption(
            onPressed: () => Navigator.pop(ctx, CompressionLevel.original),
            child: const Text('Original (Best Quality)'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(ctx, CompressionLevel.medium),
            child: const Text('Medium (Balanced)'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(ctx, CompressionLevel.small),
            child: const Text('Small (Fastest Sharing)'),
          ),
        ],
      ),
    );
    if (picked != null && mounted) {
      setState(() => _compression = picked);
    }
  }

  String _filterLabel(DocFilter f) {
    switch (f) {
      case DocFilter.original:
        return 'Original';
      case DocFilter.magicColor:
        return 'Magic';
      case DocFilter.blackAndWhite:
        return 'B & W';
      case DocFilter.grayscale:
        return 'Gray';
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }

    final currentPage = widget.project.pages[_currentIndex];

    return Scaffold(
      appBar: AppBar(
        title: GestureDetector(
          onTap: _renameDocument,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                widget.project.title,
                style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                overflow: TextOverflow.ellipsis,
              ),
              Text(
                'Page ${_currentIndex + 1} of ${_procBytes.length}',
                style: Theme.of(context).textTheme.labelSmall,
              ),
            ],
          ),
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.crop),
            tooltip: 'Crop',
            onPressed: _recropCurrent,
          ),
          IconButton(
            icon: const Icon(Icons.rotate_right),
            tooltip: 'Rotate',
            onPressed: _rotateCurrent,
          ),
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: FilledButton.icon(
              onPressed: _shareSheet,
              icon: const Icon(Icons.share, size: 18),
              label: const Text('Share'),
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          // Clean Document Preview
          Expanded(
            child: Stack(
              alignment: Alignment.center,
              children: [
                InteractiveViewer(
                  child: Image.memory(
                    _procBytes[_currentIndex],
                    gaplessPlayback: true,
                  ),
                ),
                if (_busy)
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

          // Filter Chips (No Sliders)
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Row(
              children: DocFilter.values.map((f) {
                return Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    label: Text(_filterLabel(f)),
                    selected: f == currentPage.filter,
                    onSelected: (_) => _applyFilter(_currentIndex, f),
                  ),
                );
              }).toList(),
            ),
          ),

          // Multi-Page Thumbnail Strip + Add More Pages Anytime
          SizedBox(
            height: 82,
            child: ListView.builder(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
              itemCount: _procBytes.length + 1,
              itemBuilder: (ctx, i) {
                if (i == _procBytes.length) {
                  return GestureDetector(
                    onTap: _addPages,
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
                            _procBytes[i],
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
                              horizontal: 4, vertical: 1),
                          decoration: BoxDecoration(
                            color: Colors.black87,
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Text(
                            '${i + 1}',
                            style: const TextStyle(
                                color: Colors.white, fontSize: 10),
                          ),
                        ),
                      ),
                      if (isSelected && _procBytes.length > 1)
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
                              child: const Icon(Icons.close,
                                  size: 12, color: Colors.white),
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
