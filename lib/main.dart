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
// কনফিগারেশন
// ============================================================================
const String kAppName = 'CanScan';
const String kGithubOwner = 'nsns2443';
const String kGithubRepo = 'offline_doc_scanner';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const CanScanApp());
}

// ============================================================================
// ১. মূল অ্যাপ ও প্রফেশনাল থিম (CamScanner স্টাইল টিল-গ্রিন + ডার্ক মোড)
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
        appBarTheme: const AppBarTheme(
          centerTitle: false,
          elevation: 0,
        ),
      ),
      darkTheme: ThemeData(
        colorSchemeSeed: const Color(0xFF00BFA5),
        useMaterial3: true,
        brightness: Brightness.dark,
        appBarTheme: const AppBarTheme(
          centerTitle: false,
          elevation: 0,
        ),
      ),
      home: const HomeScreen(),
    );
  }
}

// ============================================================================
// ২. অফলাইন ইমেজ প্রসেসিং (৪-কোণা পার্সপেক্টিভ ক্রপ + ফিল্টার ইঞ্জিন)
// ============================================================================
enum DocFilter { original, magicColor, blackAndWhite, grayscale }

class FilterParams {
  final Uint8List bytes;
  final DocFilter filter;
  final double brightness;
  final double contrast;
  final int rotationAngle;

  FilterParams({
    required this.bytes,
    required this.filter,
    this.brightness = 1.0,
    this.contrast = 1.0,
    this.rotationAngle = 0,
  });
}

class CropParams {
  final Uint8List bytes;
  // Normalized coordinates (0.0 to 1.0): [tlX, tlY, trX, trY, brX, brY, blX, blY]
  final List<double> corners;

  CropParams({required this.bytes, required this.corners});
}

class ImageProcessorService {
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
        .clamp(200, 2500);
    final outH = math
        .max(dist(tlX, tlY, blX, blY), dist(trX, trY, brX, brY))
        .round()
        .clamp(200, 3500);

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

    return Uint8List.fromList(img.encodeJpg(rectified, quality: 92));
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
        break;
      case DocFilter.magicColor:
        image = img.adjustColor(
          image,
          contrast: 1.42,
          saturation: 1.32,
          brightness: 1.06,
        );
        break;
      case DocFilter.grayscale:
        image = img.grayscale(image);
        image = img.adjustColor(image, contrast: 1.25);
        break;
      case DocFilter.blackAndWhite:
        image = img.grayscale(image);
        image = img.adjustColor(image, contrast: 1.65, brightness: 1.05);
        image = img.luminanceThreshold(image, threshold: 0.52);
        break;
    }

    if (p.brightness != 1.0 || p.contrast != 1.0) {
      image = img.adjustColor(
        image,
        brightness: p.brightness,
        contrast: p.contrast,
      );
    }

    return Uint8List.fromList(img.encodeJpg(image, quality: 90));
  }
}

// ============================================================================
// ৩. অফলাইন PDF ও JPEG জেনারেটর + কমপ্রেশন
// ============================================================================
enum CompressionLevel { original, medium, small }

class PdfService {
  static int _getQuality(CompressionLevel level) {
    switch (level) {
      case CompressionLevel.original:
        return 95;
      case CompressionLevel.medium:
        return 70;
      case CompressionLevel.small:
        return 40;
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
              compression == CompressionLevel.small && decoded.width > 1200
                  ? img.copyResize(decoded, width: 1200)
                  : decoded;
          finalBytes =
              Uint8List.fromList(img.encodeJpg(resized, quality: quality));
        }
      }

      final image = pw.MemoryImage(finalBytes);
      pdf.addPage(
        pw.Page(
          pageFormat: PdfPageFormat.a4,
          margin: const pw.EdgeInsets.all(8),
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
// ৪. GitHub Releases ইন-অ্যাপ অটো-আপডেট সার্ভিস (ফিক্সড ভার্সন চেক)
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
              : 'নতুন ফিচার এবং বাগ ফিক্স যুক্ত করা হয়েছে।';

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
          SnackBar(content: Text('CanScan আপ-টু-ডেট আছে (v$currentVersion)')),
        );
      }
    } catch (_) {
      if (showNoUpdateMsg && context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('আপডেট চেক করতে ইন্টারনেট কানেকশন প্রয়োজন।'),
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
          SnackBar(content: Text('ডাউনলোড ব্যর্থ হয়েছে: $e')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text('নতুন আপডেট (v${widget.latestTag})'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'বর্তমান ভার্সন: v${widget.currentVersion}',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 8),
          Text(widget.notes),
          if (_downloading) ...[
            const SizedBox(height: 16),
            LinearProgressIndicator(value: _progress),
            const SizedBox(height: 8),
            Text('ডাউনলোড হচ্ছে: ${(_progress * 100).toStringAsFixed(0)}%'),
          ],
        ],
      ),
      actions: [
        if (!_downloading)
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('পরে করব'),
          ),
        FilledButton(
          onPressed: _downloading ? null : _startDownload,
          child: const Text('এখনই আপডেট করুন'),
        ),
      ],
    );
  }
}

// ============================================================================
// ৫. হোম স্ক্রিন (প্রফেশনাল UI + স্মার্ট স্ক্যানার ও ফলব্যাক)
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
    if (mounted) {
      setState(() => _appVersion = 'v${info.version}');
    }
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

  // CamScanner-এর মতো অটো ৪-কোণা ডিটেকশন স্ক্যানার (+ স্মার্ট ফলব্যাক)
  Future<void> _startDocumentScan() async {
    final options = DocumentScannerOptions(
      documentFormat: DocumentFormat.jpeg,
      mode: ScannerMode.full,
      pageLimit: 25,
      isGalleryImport: true,
    );
    final scanner = DocumentScanner(options: options);
    try {
      final result = await scanner.scanDocument();
      if (result.images.isNotEmpty && mounted) {
        final rawPages = await Future.wait(
          result.images.map((path) => File(path).readAsBytes()),
        );
        await Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => EditorScreen(initialPages: rawPages),
          ),
        );
        _loadSavedDocs();
      }
    } catch (e) {
      // যদি কোনো ফোনে Google ML Kit সাপোর্ট না করে, তবে সরাসরি ক্যামেরা + ৪-কোণা ক্রপার ওপেন হবে
      if (!mounted) return;
      final picker = ImagePicker();
      final photo = await picker.pickImage(
        source: ImageSource.camera,
        imageQuality: 95,
      );
      if (photo != null && mounted) {
        final bytes = await photo.readAsBytes();
        final cropped = await Navigator.push<Uint8List>(
          context,
          MaterialPageRoute(
            builder: (_) => PerspectiveCropScreen(imageBytes: bytes),
          ),
        );
        if (cropped != null && mounted) {
          await Navigator.push(
            context,
            MaterialPageRoute(
              builder: (_) => EditorScreen(initialPages: [cropped]),
            ),
          );
          _loadSavedDocs();
        }
      }
    } finally {
      scanner.close();
    }
  }

  // গ্যালারি থেকে ছবি এনে ৪-কোণা ক্রপ করে এডিটরে নেওয়া
  Future<void> _importFromGallery() async {
    final picker = ImagePicker();
    final picked = await picker.pickMultiImage(imageQuality: 95);
    if (picked.isEmpty || !mounted) return;

    final List<Uint8List> finalPages = [];
    if (picked.length == 1) {
      final bytes = await picked.first.readAsBytes();
      final cropped = await Navigator.push<Uint8List>(
        context,
        MaterialPageRoute(
          builder: (_) => PerspectiveCropScreen(imageBytes: bytes),
        ),
      );
      if (cropped != null) finalPages.add(cropped);
    } else {
      for (final x in picked) {
        finalPages.add(await x.readAsBytes());
      }
    }

    if (finalPages.isNotEmpty && mounted) {
      await Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => EditorScreen(initialPages: finalPages),
        ),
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
        title: const Text('ফাইলের নাম পরিবর্তন করুন'),
        content: TextField(
          controller: controller,
          decoration: const InputDecoration(labelText: 'নতুন নাম'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('বাতিল'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, controller.text.trim()),
            child: const Text('সেভ করুন'),
          ),
        ],
      ),
    );

    if (newName != null && newName.isNotEmpty) {
      final newPath = '${file.parent.path}/$newName$ext';
      await file.rename(newPath);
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
            tooltip: 'আপডেট চেক করুন',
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
                hintText: 'ডকুমেন্ট খুঁজুন...',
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
                              .withOpacity(0.4),
                        ),
                        const SizedBox(height: 16),
                        const Text(
                          'কোনো ডকুমেন্ট নেই',
                          style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          'নিচের ক্যামেরা বাটনে ক্লিক করে স্ক্যান শুরু করুন',
                          style: Theme.of(context).textTheme.bodyMedium,
                        ),
                      ],
                    ),
                  )
                : ListView.builder(
                    padding: const EdgeInsets.fromLTRB(12, 4, 12, 100),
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
                                .withOpacity(0.5),
                          ),
                        ),
                        child: ListTile(
                          leading: isPdf
                              ? Container(
                                  width: 44,
                                  height: 44,
                                  decoration: BoxDecoration(
                                    color: Colors.red.withOpacity(0.12),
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
                          trailing: PopupMenuButton<String>(
                            onSelected: (val) {
                              if (val == 'share') {
                                Share.shareXFiles([XFile(file.path)]);
                              } else if (val == 'rename') {
                                _renameFile(file);
                              } else if (val == 'delete') {
                                _deleteFile(file);
                              }
                            },
                            itemBuilder: (_) => const [
                              PopupMenuItem(
                                value: 'share',
                                child: Text('শেয়ার করুন'),
                              ),
                              PopupMenuItem(
                                value: 'rename',
                                child: Text('নাম বদলান'),
                              ),
                              PopupMenuItem(
                                value: 'delete',
                                child: Text('ডিলিট করুন'),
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
            tooltip: 'গ্যালারি থেকে ইমপোর্ট',
            child: const Icon(Icons.photo_library),
          ),
          const SizedBox(height: 12),
          FloatingActionButton.extended(
            heroTag: 'camera',
            onPressed: _startDocumentScan,
            icon: const Icon(Icons.camera_alt),
            label: const Text('স্ক্যান করুন'),
          ),
        ],
      ),
    );
  }
}

// ============================================================================
// ৬. CamScanner স্টাইল ৪-কোণা পার্সপেক্টিভ ক্রপার স্ক্রিন
// ============================================================================
class PerspectiveCropScreen extends StatefulWidget {
  final Uint8List imageBytes;
  const PerspectiveCropScreen({super.key, required this.imageBytes});

  @override
  State<PerspectiveCropScreen> createState() => _PerspectiveCropScreenState();
}

class _PerspectiveCropScreenState extends State<PerspectiveCropScreen> {
  // Normalized 4 corners: TopLeft, TopRight, BottomRight, BottomLeft
  List<Offset> _corners = const [
    Offset(0.08, 0.08),
    Offset(0.92, 0.08),
    Offset(0.92, 0.92),
    Offset(0.08, 0.92),
  ];

  bool _cropping = false;
  int? _activeCorner;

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
    if (mounted) {
      Navigator.pop(context, result);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: const Text('৪ কোণা ঠিক করুন'),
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
            child: const Text('ফুল পেজ', style: TextStyle(color: Colors.tealAccent)),
          ),
          FilledButton(
            onPressed: _cropping ? null : _confirmCrop,
            child: _cropping
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Text('ক্রপ করুন'),
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: LayoutBuilder(
            builder: (context, constraints) {
              return Stack(
                alignment: Alignment.center,
                children: [
                  Image.memory(
                    widget.imageBytes,
                    fit: BoxFit.contain,
                  ),
                  Positioned.fill(
                    child: LayoutBuilder(
                      builder: (ctx, box) {
                        final w = box.maxWidth;
                        final h = box.maxHeight;
                        return GestureDetector(
                          onPanStart: (details) {
                            final pos = details.localPosition;
                            int? closest;
                            double minDist = 60.0;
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
                            setState(() {
                              _corners = List.from(_corners);
                              _corners[_activeCorner!] = Offset(
                                (pos.dx / w).clamp(0.0, 1.0),
                                (pos.dy / h).clamp(0.0, 1.0),
                              );
                            });
                          },
                          onPanEnd: (_) => _activeCorner = null,
                          child: CustomPaint(
                            painter: _CropOverlayPainter(_corners),
                            size: Size(w, h),
                          ),
                        );
                      },
                    ),
                  ),
                ],
              );
            },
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
    final pts =
        corners.map((c) => Offset(c.dx * size.width, c.dy * size.height)).toList();

    final linePaint = Paint()
      ..color = const Color(0xFF00E5B4)
      ..strokeWidth = 3.0
      ..style = PaintingStyle.stroke;

    final path = Path()
      ..moveTo(pts[0].dx, pts[0].dy)
      ..lineTo(pts[1].dx, pts[1].dy)
      ..lineTo(pts[2].dx, pts[2].dy)
      ..lineTo(pts[3].dx, pts[3].dy)
      ..close();

    canvas.drawPath(path, linePaint);

    final handleFill = Paint()..color = const Color(0xFF00BFA5);
    final handleStroke = Paint()
      ..color = Colors.white
      ..strokeWidth = 3.0
      ..style = PaintingStyle.stroke;

    for (final pt in pts) {
      canvas.drawCircle(pt, 13, handleFill);
      canvas.drawCircle(pt, 13, handleStroke);
    }
  }

  @override
  bool shouldRepaint(covariant _CropOverlayPainter oldDelegate) => true;
}

// ============================================================================
// ৭. এডিটর স্ক্রিন (ফিল্টার, ৪-কোণা ক্রপ, রোটেট, ব্রাইটনেস, কনট্রাস্ট, এক্সপোর্ট)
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
  int _currentIndex = 0;
  DocFilter _selectedFilter = DocFilter.magicColor;
  double _brightness = 1.0;
  double _contrast = 1.0;
  int _rotation = 0;
  bool _isProcessing = false;
  CompressionLevel _compression = CompressionLevel.medium;

  @override
  void initState() {
    super.initState();
    _rawPages = List.from(widget.initialPages);
    _processedPages = List.from(widget.initialPages);
    _applyCurrentFilter();
  }

  Future<void> _applyCurrentFilter() async {
    setState(() => _isProcessing = true);
    final result = await ImageProcessorService.processFilter(
      FilterParams(
        bytes: _rawPages[_currentIndex],
        filter: _selectedFilter,
        brightness: _brightness,
        contrast: _contrast,
        rotationAngle: _rotation,
      ),
    );
    if (mounted) {
      setState(() {
        _processedPages[_currentIndex] = result;
        _isProcessing = false;
      });
    }
  }

  Future<void> _openManualCrop() async {
    final cropped = await Navigator.push<Uint8List>(
      context,
      MaterialPageRoute(
        builder: (_) => PerspectiveCropScreen(imageBytes: _rawPages[_currentIndex]),
      ),
    );
    if (cropped != null && mounted) {
      _rawPages[_currentIndex] = cropped;
      _rotation = 0;
      _applyCurrentFilter();
    }
  }

  Future<void> _exportDocument({required bool asPdf}) async {
    final controller = TextEditingController(
      text: 'CanScan_${DateTime.now().millisecondsSinceEpoch}',
    );
    final fileName = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(asPdf ? 'PDF সেভ করুন' : 'JPEG সেভ করুন'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: controller,
              decoration: const InputDecoration(labelText: 'ফাইলের নাম'),
            ),
            if (asPdf) ...[
              const SizedBox(height: 12),
              DropdownButtonFormField<CompressionLevel>(
                value: _compression,
                decoration:
                    const InputDecoration(labelText: 'ফাইল সাইজ (Compression)'),
                items: const [
                  DropdownMenuItem(
                    value: CompressionLevel.original,
                    child: Text('Original (সর্বোচ্চ কোয়ালিটি)'),
                  ),
                  DropdownMenuItem(
                    value: CompressionLevel.medium,
                    child: Text('Medium (ব্যালেন্সড)'),
                  ),
                  DropdownMenuItem(
                    value: CompressionLevel.small,
                    child: Text('Small (কম সাইজ)'),
                  ),
                ],
                onChanged: (v) => _compression = v ?? CompressionLevel.medium,
              ),
            ],
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('বাতিল'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, controller.text),
            child: const Text('সেভ ও শেয়ার'),
          ),
        ],
      ),
    );

    if (fileName == null) return;
    final savedFile = asPdf
        ? await PdfService.generatePdf(
            pageImages: _processedPages,
            fileName: fileName,
            compression: _compression,
          )
        : await PdfService.saveAsJpeg(
            imageBytes: _processedPages[_currentIndex],
            fileName: fileName,
          );

    if (mounted) {
      await Share.shareXFiles([XFile(savedFile.path)]);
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
    return Scaffold(
      appBar: AppBar(
        title: Text('পৃষ্ঠা ${_currentIndex + 1} / ${_processedPages.length}'),
        actions: [
          IconButton(
            icon: const Icon(Icons.crop),
            tooltip: '৪ কোণা ক্রপ',
            onPressed: _openManualCrop,
          ),
          IconButton(
            icon: const Icon(Icons.rotate_right),
            tooltip: 'ঘোরান (Rotate)',
            onPressed: () {
              _rotation = (_rotation + 90) % 360;
              _applyCurrentFilter();
            },
          ),
          IconButton(
            icon: const Icon(Icons.image),
            tooltip: 'JPEG সেভ',
            onPressed: () => _exportDocument(asPdf: false),
          ),
          FilledButton.icon(
            onPressed: () => _exportDocument(asPdf: true),
            icon: const Icon(Icons.picture_as_pdf, size: 18),
            label: const Text('PDF'),
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: Stack(
              alignment: Alignment.center,
              children: [
                InteractiveViewer(
                  child: Image.memory(_processedPages[_currentIndex]),
                ),
                if (_isProcessing) const CircularProgressIndicator(),
                if (_processedPages.length > 1) ...[
                  if (_currentIndex > 0)
                    Positioned(
                      left: 8,
                      child: IconButton.filledTonal(
                        icon: const Icon(Icons.chevron_left),
                        onPressed: () {
                          setState(() {
                            _currentIndex--;
                            _rotation = 0;
                          });
                        },
                      ),
                    ),
                  if (_currentIndex < _processedPages.length - 1)
                    Positioned(
                      right: 8,
                      child: IconButton.filledTonal(
                        icon: const Icon(Icons.chevron_right),
                        onPressed: () {
                          setState(() {
                            _currentIndex++;
                            _rotation = 0;
                          });
                        },
                      ),
                    ),
                ],
              ],
            ),
          ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Row(
              children: DocFilter.values.map((f) {
                return Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    label: Text(_filterLabel(f)),
                    selected: f == _selectedFilter,
                    onSelected: (_) {
                      _selectedFilter = f;
                      _applyCurrentFilter();
                    },
                  ),
                );
              }).toList(),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              children: [
                const Icon(Icons.brightness_6, size: 20),
                Expanded(
                  child: Slider(
                    value: _brightness,
                    min: 0.6,
                    max: 1.4,
                    onChangeEnd: (_) => _applyCurrentFilter(),
                    onChanged: (v) => setState(() => _brightness = v),
                  ),
                ),
                const Icon(Icons.contrast, size: 20),
                Expanded(
                  child: Slider(
                    value: _contrast,
                    min: 0.6,
                    max: 1.8,
                    onChangeEnd: (_) => _applyCurrentFilter(),
                    onChanged: (v) => setState(() => _contrast = v),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
        ],
      ),
    );
  }
}
