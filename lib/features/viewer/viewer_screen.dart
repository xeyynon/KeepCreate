import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:video_player/video_player.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:path_provider/path_provider.dart';
import 'package:flutter_pdfview/flutter_pdfview.dart';
import '../dashboard/dashboard_provider.dart';
import '../dashboard/dashboard_screen.dart' show downloadToDevice;
import '../../core/providers.dart';
import '../../core/theme/app_theme.dart';
import '../../core/telegram/models.dart';

class ViewerScreen extends ConsumerStatefulWidget {
  final String fileId;
  const ViewerScreen({super.key, required this.fileId});

  @override
  ConsumerState<ViewerScreen> createState() => _ViewerScreenState();
}

class _ViewerScreenState extends ConsumerState<ViewerScreen> {
  // Video fields
  VideoPlayerController? _videoController;
  bool _isVideoInitialized = false;
  bool _isPlayingVideo = false;

  // Audio fields
  // Made on first use, so a non-audio file never starts the audio plugin.
  AudioPlayer? _audio;
  AudioPlayer get _audioPlayer => _audio ??= AudioPlayer();
  PlayerState _audioState = PlayerState.stopped;
  Duration _audioPosition = Duration.zero;
  Duration _audioDuration = Duration.zero;

  // Text fields
  String? _textContent;
  bool _isLoadingText = false;
  String? _textError;

  // PDF fields. The decrypted PDF is handed to the view as bytes in memory;
  // no plaintext file is written (security review S11).
  Uint8List? _pdfBytes;
  bool _isLoadingPdf = false;
  String? _pdfError;

  @override
  void initState() {
    super.initState();
    _initPlayers();
  }

  void _initPlayers() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final state = ref.read(dashboardProvider);
      final file = state.files.firstWhere(
        (f) => f.id == widget.fileId,
        orElse: () => throw Exception('File not found'),
      );

      final proxy = ref.read(localStreamProxyProvider);
      final streamUrl = proxy.getStreamUrl(file.id);

      if (file.isVideo) {
        _videoController = VideoPlayerController.networkUrl(Uri.parse(streamUrl))
          ..initialize().then((_) {
            setState(() {
              _isVideoInitialized = true;
            });
            _videoController!.play();
            setState(() {
              _isPlayingVideo = true;
            });
          });
        _videoController!.addListener(() {
          if (mounted) {
            setState(() {
              _isPlayingVideo = _videoController!.value.isPlaying;
            });
          }
        });
      } else if (file.isAudio) {
        _audioPlayer.setSourceUrl(streamUrl).then((_) {
          _audioPlayer.play(UrlSource(streamUrl));
        });

        _audioPlayer.onPlayerStateChanged.listen((s) {
          if (mounted) setState(() => _audioState = s);
        });
        _audioPlayer.onPositionChanged.listen((p) {
          if (mounted) setState(() => _audioPosition = p);
        });
        _audioPlayer.onDurationChanged.listen((d) {
          if (mounted) setState(() => _audioDuration = d);
        });
      } else if (file.isPdf) {
        _loadPdf(file);
      } else if (file.isText) {
        _loadText(file);
      }
    });
  }

  Future<void> _loadText(TgFile file) async {
    setState(() {
      _isLoadingText = true;
      _textError = null;
    });
    try {
      final client = ref.read(telegramClientProvider);
      final bytes = await client.streamFile(file).expand((x) => x).toList();
      final decoded = utf8.decode(bytes, allowMalformed: true);
      if (mounted) {
        setState(() {
          _textContent = decoded;
          _isLoadingText = false;
        });
      }
    } catch (e) {
      debugPrint('Viewer text load failed: ${errorForLog(e)}');
      if (mounted) {
        setState(() {
          _textError = 'Keepcrate could not open the text. ${viewerErrorMessage(e)}';
          _isLoadingText = false;
        });
      }
    }
  }

  Future<void> _loadPdf(TgFile file) async {
    setState(() {
      _isLoadingPdf = true;
      _pdfError = null;
    });
    try {
      final client = ref.read(telegramClientProvider);
      final builder = BytesBuilder(copy: false);
      await for (final chunk in client.streamFile(file)) {
        builder.add(chunk);
      }
      final bytes = builder.takeBytes();

      if (mounted) {
        setState(() {
          _pdfBytes = bytes;
          _isLoadingPdf = false;
        });
      }
    } catch (e) {
      debugPrint('Viewer PDF load failed: ${errorForLog(e)}');
      if (mounted) {
        setState(() {
          _pdfError = 'Keepcrate could not open the PDF. ${viewerErrorMessage(e)}';
          _isLoadingPdf = false;
        });
      }
    }
  }

  @override
  void dispose() {
    _videoController?.dispose();
    _audio?.dispose();
    if (_pdfBytes != null) _pdfBytes!.fillRange(0, _pdfBytes!.length, 0);
    _pdfBytes = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(dashboardProvider);
    final file = state.files.firstWhere(
      (f) => f.id == widget.fileId,
      orElse: () => TgFile(
        id: '',
        name: 'Wait…',
        size: 0,
        path: '/',
        mimeType: 'application/octet-stream',
        uploadedAt: DateTime.now(),
        isChunked: false,
        totalChunks: 0,
        chunkMessageIds: [],
        chunkFileIds: [],
      ),
    );

    final proxy = ref.read(localStreamProxyProvider);
    final streamUrl = file.id.isNotEmpty ? proxy.getStreamUrl(file.id) : '';

    final isMedia = file.isImage || file.isVideo || file.isAudio;
    final bgColor = isMedia ? Colors.black : Theme.of(context).scaffoldBackgroundColor;
    final appBarBg = isMedia ? Colors.black.withValues(alpha: 0.5) : AppTheme.getSurfaceColor(context);
    final appBarTextCol = isMedia ? Colors.white : AppTheme.getTextPrimary(context);
    final iconColor = isMedia ? Colors.white : AppTheme.getTextPrimary(context);

    return Scaffold(
      backgroundColor: bgColor,
      appBar: AppBar(
        backgroundColor: appBarBg,
        elevation: 0,
        title: Text(
          file.name,
          style: TextStyle(fontSize: 16, color: appBarTextCol, fontWeight: FontWeight.bold),
        ),
        leading: IconButton(
          icon: Icon(Icons.arrow_back, color: iconColor),
          onPressed: () => Navigator.pop(context),
        ),
      ),
      body: Center(
        child: file.id.isEmpty
            ? CircularProgressIndicator(color: AppTheme.ink(context))
            : _buildViewerContent(file, streamUrl),
      ),
    );
  }

  Widget _buildViewerContent(TgFile file, String url) {
    if (file.isImage) {
      return _buildImageViewer(url);
    } else if (file.isVideo) {
      return _buildVideoPlayer();
    } else if (file.isAudio) {
      return _buildAudioPlayer(file);
    } else if (file.isPdf) {
      return _buildPdfViewer(file);
    } else if (file.isText) {
      return _buildTextViewer(file);
    } else {
      return Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.insert_drive_file_rounded, size: 80, color: AppTheme.getTextSecondary(context)),
          const SizedBox(height: 16),
          Text('Keepcrate has no preview for this file type', style: TextStyle(color: AppTheme.getTextPrimary(context))),
          const SizedBox(height: 24),
          // B-16: the same flow as the file menu (folder pick, never overwrite, "Saved as").
          ElevatedButton.icon(
            icon: const Icon(Icons.download),
            label: const Text('Download file'),
            onPressed: () => downloadToDevice(context, ref, file),
          ),
        ],
      );
    }
  }

  Widget _buildPdfViewer(TgFile file) {
    if (_isLoadingPdf) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            CircularProgressIndicator(color: AppTheme.ink(context)),
            const SizedBox(height: 16),
            Text('Wait while Keepcrate opens the PDF.', style: TextStyle(color: AppTheme.getTextSecondary(context))),
          ],
        ),
      );
    }

    if (_pdfError != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24.0),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(Icons.error_outline_rounded, size: 60, color: AppTheme.stamp(context)),
              const SizedBox(height: 16),
              Text(
                _pdfError!,
                style: TextStyle(color: AppTheme.stamp(context)),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 24),
              ElevatedButton(onPressed: () => _loadPdf(file), child: const Text('Retry')),
            ],
          ),
        ),
      );
    }

    if (_pdfBytes != null) {
      return PDFView(
        pdfData: _pdfBytes!,
        enableSwipe: true,
        swipeHorizontal: false,
        autoSpacing: true,
        pageFling: true,
        onError: (error) {
          debugPrint('PDF view failed: ${error.runtimeType}');
          setState(() {
            _pdfError = pdfRenderError;
          });
        },
      );
    }

    return const SizedBox();
  }

  Widget _buildTextViewer(TgFile file) {
    if (_isLoadingText) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            CircularProgressIndicator(color: AppTheme.ink(context)),
            const SizedBox(height: 16),
            Text('Wait while Keepcrate opens the file.', style: TextStyle(color: AppTheme.getTextSecondary(context))),
          ],
        ),
      );
    }

    if (_textError != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24.0),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(Icons.error_outline_rounded, size: 60, color: AppTheme.stamp(context)),
              const SizedBox(height: 16),
              Text(
                _textError!,
                style: TextStyle(color: AppTheme.stamp(context)),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 24),
              ElevatedButton(onPressed: () => _loadText(file), child: const Text('Retry')),
            ],
          ),
        ),
      );
    }

    if (_textContent != null) {
      final lines = _textContent!.split('\n');
      final totalLines = lines.length;
      final lineNumbers = Iterable<int>.generate(totalLines).map((e) => '${e + 1}').join('\n');
      return Container(
        margin: const EdgeInsets.all(16),
        decoration: BoxDecoration(color: AppTheme.surface(context), borderRadius: BorderRadius.circular(10)),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(10),
          child: SingleChildScrollView(
            scrollDirection: Axis.vertical,
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 16.0, horizontal: 20.0),
                child: IntrinsicHeight(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // Line numbers column
                      Text(
                        lineNumbers,
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 12,
                          color: AppTheme.muted(context),
                          height: 1.5,
                        ),
                        textAlign: TextAlign.right,
                      ),
                      const SizedBox(width: 16),
                      // Separator line
                      VerticalDivider(width: 1, thickness: 1, color: AppTheme.line(context)),
                      const SizedBox(width: 16),
                      // Text content column
                      Text(
                        _textContent!,
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 12,
                          color: AppTheme.getTextPrimary(context),
                          height: 1.5,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return const SizedBox();
  }

  Widget _buildImageViewer(String url) {
    return InteractiveViewer(
      minScale: 0.5,
      maxScale: 4.0,
      child: Image.network(
        url,
        loadingBuilder: (context, child, loadingProgress) {
          if (loadingProgress == null) return child;
          return const Center(child: CircularProgressIndicator(color: AppTheme.paper7527));
        },
        errorBuilder: (context, error, stackTrace) {
          return const Text('Keepcrate could not show the image.', style: TextStyle(color: Colors.white));
        },
      ),
    );
  }

  Widget _buildVideoPlayer() {
    if (!_isVideoInitialized) {
      return const Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            CircularProgressIndicator(color: AppTheme.paper7527),
            SizedBox(height: 16),
            Text('Wait while Keepcrate opens the video.', style: TextStyle(color: AppTheme.pencil7530)),
          ],
        ),
      );
    }

    final duration = _videoController!.value.duration;
    final position = _videoController!.value.position;

    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Expanded(
          child: Center(
            child: AspectRatio(
              aspectRatio: _videoController!.value.aspectRatio,
              child: Stack(
                alignment: Alignment.bottomCenter,
                children: [
                  VideoPlayer(_videoController!),

                  // Big Play/Pause Toggle overlay
                  Center(
                    child: IconButton(
                      iconSize: 64,
                      icon: Icon(
                        _isPlayingVideo ? Icons.pause_circle_filled_rounded : Icons.play_circle_filled_rounded,
                        color: Colors.white.withValues(alpha: 0.85),
                      ),
                      onPressed: () {
                        setState(() {
                          if (_isPlayingVideo) {
                            _videoController!.pause();
                          } else {
                            _videoController!.play();
                          }
                        });
                      },
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),

        // Controls bar
        Container(
          color: Colors.black.withValues(alpha: 0.7),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Column(
            children: [
              // Slider progress
              VideoProgressIndicator(
                _videoController!,
                allowScrubbing: true,
                colors: const VideoProgressColors(
                  playedColor: AppTheme.paper7527,
                  bufferedColor: AppTheme.pencil7530,
                  backgroundColor: AppTheme.pencil405,
                ),
              ),
              const SizedBox(height: 8),

              // Action buttons & time labels
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(_formatDuration(position), style: const TextStyle(color: AppTheme.pencil7530, fontSize: 12)),
                  Row(
                    children: [
                      IconButton(
                        icon: const Icon(Icons.replay_10_rounded, color: Colors.white),
                        onPressed: () {
                          final newPos = position - const Duration(seconds: 10);
                          _videoController!.seekTo(newPos < Duration.zero ? Duration.zero : newPos);
                        },
                      ),
                      IconButton(
                        icon: Icon(
                          _isPlayingVideo ? Icons.pause_rounded : Icons.play_arrow_rounded,
                          color: Colors.white,
                        ),
                        onPressed: () {
                          setState(() {
                            if (_isPlayingVideo) {
                              _videoController!.pause();
                            } else {
                              _videoController!.play();
                            }
                          });
                        },
                      ),
                      IconButton(
                        icon: const Icon(Icons.forward_10_rounded, color: Colors.white),
                        onPressed: () {
                          final newPos = position + const Duration(seconds: 10);
                          _videoController!.seekTo(newPos > duration ? duration : newPos);
                        },
                      ),
                    ],
                  ),
                  Text(_formatDuration(duration), style: const TextStyle(color: AppTheme.pencil7530, fontSize: 12)),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildAudioPlayer(TgFile file) {
    final active = _audioState == PlayerState.playing;

    return Padding(
      padding: const EdgeInsets.all(32.0),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          // Album Art Disk container
          Container(
            width: 160,
            height: 160,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(color: AppTheme.paper7527, width: 2),
            ),
            child: const Center(child: Icon(Icons.music_note_rounded, size: 64, color: AppTheme.paper7527)),
          ),

          const SizedBox(height: 48),

          Text(
            file.name,
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.white),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 8),
          Text(file.formattedSize, style: const TextStyle(color: AppTheme.pencil7530, fontSize: 13)),

          const SizedBox(height: 32),

          // Slider
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              activeTrackColor: AppTheme.paper7527,
              inactiveTrackColor: AppTheme.pencil405,
              thumbColor: AppTheme.paper7527,
              overlayColor: AppTheme.paper7527.withValues(alpha: 0.2),
              trackHeight: 4,
            ),
            child: Slider(
              min: 0.0,
              max: _audioDuration.inMilliseconds.toDouble() == 0.0 ? 1.0 : _audioDuration.inMilliseconds.toDouble(),
              value: _audioPosition.inMilliseconds.toDouble().clamp(
                0.0,
                _audioDuration.inMilliseconds.toDouble() == 0.0 ? 1.0 : _audioDuration.inMilliseconds.toDouble(),
              ),
              onChanged: (value) {
                _audioPlayer.seek(Duration(milliseconds: value.toInt()));
              },
            ),
          ),

          // Time labels
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(_formatDuration(_audioPosition), style: const TextStyle(color: AppTheme.pencil7530, fontSize: 12)),
                Text(_formatDuration(_audioDuration), style: const TextStyle(color: AppTheme.pencil7530, fontSize: 12)),
              ],
            ),
          ),

          const SizedBox(height: 24),

          // Player Buttons
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              IconButton(
                iconSize: 32,
                icon: const Icon(Icons.replay_10_rounded, color: Colors.white),
                onPressed: () {
                  final newPos = _audioPosition - const Duration(seconds: 10);
                  _audioPlayer.seek(newPos < Duration.zero ? Duration.zero : newPos);
                },
              ),
              const SizedBox(width: 24),
              Container(
                decoration: const BoxDecoration(shape: BoxShape.circle, color: AppTheme.paper7527),
                child: IconButton(
                  iconSize: 50,
                  tooltip: active ? 'Pause' : 'Play',
                  icon: Icon(active ? Icons.pause_rounded : Icons.play_arrow_rounded, color: AppTheme.black4C),
                  onPressed: () {
                    if (active) {
                      _audioPlayer.pause();
                    } else {
                      _audioPlayer.resume();
                    }
                  },
                ),
              ),
              const SizedBox(width: 24),
              IconButton(
                iconSize: 32,
                icon: const Icon(Icons.forward_10_rounded, color: Colors.white),
                onPressed: () {
                  final newPos = _audioPosition + const Duration(seconds: 10);
                  _audioPlayer.seek(newPos > _audioDuration ? _audioDuration : newPos);
                },
              ),
            ],
          ),
        ],
      ),
    );
  }

  String _formatDuration(Duration d) {
    final minutes = d.inMinutes.toString().padLeft(2, '0');
    final seconds = (d.inSeconds % 60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }
}

/// Shown when the PDF view cannot draw the decrypted bytes.
const pdfRenderError = 'Keepcrate could not show the PDF. The file is damaged or is not a PDF. '
    'Download the file to open it in a different app.';

/// Deletes decrypted PDFs that older versions of the viewer left in the temp
/// folder as `temp_<id>.pdf` (security review S11). The viewer no longer
/// writes them. Run once at app start; best effort, never throws.
Future<int> cleanupLeftoverPdfTemps({Directory? dir}) async {
  var removed = 0;
  try {
    final d = dir ?? await getTemporaryDirectory();
    if (!await d.exists()) return 0;
    await for (final e in d.list(followLinks: false)) {
      final name = e.uri.pathSegments.isEmpty ? '' : e.uri.pathSegments.last;
      if (e is File && isLeftoverPdfTemp(name)) {
        try {
          await e.delete();
          removed++;
        } catch (_) {}
      }
    }
  } catch (_) {}
  return removed;
}

/// Matches only the names the old viewer wrote.
@visibleForTesting
bool isLeftoverPdfTemp(String name) => RegExp(r'^temp_[^/\\]+\.pdf$').hasMatch(name);
