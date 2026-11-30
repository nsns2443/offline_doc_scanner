import 'dart:io';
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
// কনফিগারেশন: এখানে আপনার GitHub ইউজারনেম ও রিপোজিটরির নাম দিন
// ============================================================================
const String kGithubOwner = 'nsns2443';
const String kGithubRepo = 'offline_doc_scanner';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const OfflineScannerApp());
}

// ============================================================================
// ১. মূল অ্যাপ ও ডার্ক মোড থিম
// ============================================================================
class OfflineScannerApp extends StatelessWidget {
  const OfflineScannerApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Offline Doc Scanner',
      debugShowCheckedModeBanner: false,
      themeMode: ThemeMode.system,
      theme: ThemeData(
        colorSchemeSeed: Colors.teal,
        useMaterial3: true,
        brightness: Brightness.light,
      ),
      darkTheme: ThemeData(
        colorSchemeSeed: Colors.teal,
        useMaterial3: true,
        brightness: Brightness.dark,
      ),
      home: const HomeScreen(),
    );
  }
}

// ============================================================================
// ২. অফলাইন ইমেজ ফিল্টার ইঞ্জিন (Isolate-এ রান হয়, তাই অ্যাপ ল্যাগ করবে না)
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

class ImageFilterService {
  static Future<Uint8List> processImage(FilterParams params) async {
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
          contrast: 1.45,
          saturation: 1.35,
          brightness: 1.06,
        );
        break;
      case DocFilter.grayscale:
        image = img.grayscale(image);
        image = img.adjustColor(image, contrast: 1.2);
        break;
      case DocFilter.blackAndWhite:
        image = img.grayscale(image);
        image = img.adjustColor(image, contrast: 1.6, brightness: 1.05);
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
// ৩. অফলাইন PDF ও JPEG জেনারেটর + কমপ্রেশন সার্ভিস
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
    final scansDir = Directory('${dir.path}/scans');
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
        ? 'Scan_${DateTime.now().millisecondsSinceEpoch}'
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
        ? 'Image_${DateTime.now().millisecondsSinceEpoch}'
        : safeName;
    final file = File('${docsDir.path}/$finalName.jpg');
    await file.writeAsBytes(imageBytes);
    return file;
  }
}

// ============================================================================
// ৪. GitHub Releases থেকে ইন-অ্যাপ অটো-আপডেট সার্ভিস
// ============================================================================
class GithubUpdaterService {
  static Future<void> checkForUpdate(
    BuildContext context, {
    bool showNoUpdateMsg = false,
  }) async {
    try {
      final packageInfo = await PackageInfo.fromPlatform();
      final currentVersion = packageInfo.version;

      final response = await Dio().get(
        'https://api.github.com/repos/$kGithubOwner/$kGithubRepo/releases/latest',
      );

      final data = response.data;
      final latestTag = (data['tag_name'] as String).replaceFirst('v', '');
      final releaseNotes =
          data['body'] ?? 'নতুন ফিচার এবং বাগ ফিক্স যুক্ত করা হয়েছে।';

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
            notes: releaseNotes,
            apkUrl: apkAsset['browser_download_url'],
          ),
        );
      } else if (showNoUpdateMsg && context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('অ্যাপটি আপ-টু-ডেট আছে (v$currentVersion)')),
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
    final l = latest.split('.').map(int.tryParse).toList();
    final c = current.split('.').map(int.tryParse).toList();
    for (int i = 0; i < 3; i++) {
      final lv = i < l.length ? (l[i] ?? 0) : 0;
      final cv = i < c.length ? (c[i] ?? 0) : 0;
      if (lv > cv) return true;
      if (lv < cv) return false;
    }
    return false;
  }
}

class _UpdateDownloadDialog extends StatefulWidget {
  final String latestTag;
  final String notes;
  final String apkUrl;

  const _UpdateDownloadDialog({
    required this.latestTag,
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
      final savePath = '${tempDir.path}/scanner_update_v${widget.latestTag}.apk';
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
// ৫. হোম স্ক্রিন (রিসেন্ট ডকুমেন্ট, সার্চ, রিনেম, ডিলিট ও শেয়ার)
// ============================================================================
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  List<File> _savedFiles = [];
  String _searchQuery = '';

  @override
  void initState() {
    super.initState();
    _loadSavedDocs();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      GithubUpdaterService.checkForUpdate(context);
    });
  }

  Future<void> _loadSavedDocs() async {
    final scansDir = await PdfService.getScansDirectory();
    final files = scansDir
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.pdf') || f.path.endsWith('.jpg'))
        .toList()
      ..sort((a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()));
    setState(() => _savedFiles = files);
  }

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
    } finally {
      scanner.close();
    }
  }

  Future<void> _importFromGallery() async {
    final picker = ImagePicker();
    final picked = await picker.pickMultiImage();
    if (picked.isNotEmpty && mounted) {
      final rawPages = await Future.wait(picked.map((x) => x.readAsBytes()));
      await Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => EditorScreen(initialPages: rawPages),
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
        title: const Text('Offline Scanner'),
        actions: [
          IconButton(
            icon: const Icon(Icons.system_update),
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
            padding: const EdgeInsets.all(12),
            child: TextField(
              decoration: InputDecoration(
                hintText: 'ডকুমেন্ট খুঁজুন...',
                prefixIcon: const Icon(Icons.search),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
              onChanged: (v) => setState(() => _searchQuery = v),
            ),
          ),
          Expanded(
            child: filtered.isEmpty
                ? const Center(
                    child: Text(
                      'কোনো ডকুমেন্ট নেই।\nনিচের বাটনে ক্লিক করে স্ক্যান শুরু করুন।',
                      textAlign: TextAlign.center,
                    ),
                  )
                : ListView.builder(
                    itemCount: filtered.length,
                    itemBuilder: (ctx, i) {
                      final file = filtered[i];
                      final name = file.path.split('/').last;
                      final isPdf = name.endsWith('.pdf');
                      final sizeKb =
                          (file.lengthSync() / 1024).toStringAsFixed(1);
                      final date = file.lastModifiedSync();
                      final dateStr =
                          '${date.day}/${date.month}/${date.year}';

                      return ListTile(
                        leading: Icon(
                          isPdf ? Icons.picture_as_pdf : Icons.image,
                          color: isPdf ? Colors.redAccent : Colors.teal,
                          size: 36,
                        ),
                        title: Text(name),
                        subtitle: Text('$sizeKb KB • $dateStr'),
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
                            PopupMenuItem(value: 'share', child: Text('শেয়ার করুন')),
                            PopupMenuItem(value: 'rename', child: Text('নাম বদলান')),
                            PopupMenuItem(value: 'delete', child: Text('ডিলিট করুন')),
                          ],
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
            icon: const Icon(Icons.document_scanner),
            label: const Text('স্ক্যান করুন'),
          ),
        ],
      ),
    );
  }
}

// ============================================================================
// ৬. এডিটর স্ক্রিন (ফিল্টার, রোটেট, ব্রাইটনেস, কনট্রাস্ট, মাল্টি-পেজ ও এক্সপোর্ট)
// ============================================================================
class EditorScreen extends StatefulWidget {
  final List<Uint8List> initialPages;
  const EditorScreen({super.key, required this.initialPages});

  @override
  State<EditorScreen> createState() => _EditorScreenState();
}

class _EditorScreenState extends State<EditorScreen> {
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
    _processedPages = List.from(widget.initialPages);
    _applyCurrentFilter();
  }

  Future<void> _applyCurrentFilter() async {
    setState(() => _isProcessing = true);
    final result = await ImageFilterService.processImage(
      FilterParams(
        bytes: widget.initialPages[_currentIndex],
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

  Future<void> _exportDocument({required bool asPdf}) async {
    final controller = TextEditingController(
      text: 'Doc_${DateTime.now().millisecondsSinceEpoch}',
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

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text('পৃষ্ঠা ${_currentIndex + 1} / ${_processedPages.length}'),
        actions: [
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
            tooltip: 'JPEG হিসেবে সেভ',
            onPressed: () => _exportDocument(asPdf: false),
          ),
          FilledButton.icon(
            onPressed: () => _exportDocument(asPdf: true),
            icon: const Icon(Icons.picture_as_pdf),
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
                    label: Text(f.name.toUpperCase()),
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
