import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:video_player/video_player.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:flutter_animate/flutter_animate.dart';
import 'package:path_provider/path_provider.dart';
import 'package:flutter_pdfview/flutter_pdfview.dart';
import 'package:file_picker/file_picker.dart';
import '../dashboard/dashboard_provider.dart';
import '../../core/providers.dart';
import '../../core/theme/app_theme.dart';
import '../../core/telegram/models.dart';

class ViewerScreen extends ConsumerStatefulWidget {
  final String fileId;
  const ViewerScreen({Key? key, required this.fileId}) : super(key: key);

  @override
  ConsumerState<ViewerScreen> createState() => _ViewerScreenState();
}

class _ViewerScreenState extends ConsumerState<ViewerScreen> {
  // Video fields
  VideoPlayerController? _videoController;
  bool _isVideoInitialized = false;
  bool _isPlayingVideo = false;

  // Audio fields
  final AudioPlayer _audioPlayer = AudioPlayer();
  PlayerState _audioState = PlayerState.stopped;
  Duration _audioPosition = Duration.zero;
  Duration _audioDuration = Duration.zero;

  // Text fields
  String? _textContent;
  bool _isLoadingText = false;
  String? _textError;

  // PDF fields
  String? _pdfPath;
  bool _isLoadingPdf = false;
  String? _pdfError;
  File? _tempPdfFile;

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
      if (mounted) {
        setState(() {
          _textError = 'Failed to load text: $e';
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
      final bytes = await client.streamFile(file).expand((x) => x).toList();
      
      final tempDir = await getTemporaryDirectory();
      final tempFile = File('${tempDir.path}/temp_${file.id}.pdf');
      await tempFile.writeAsBytes(bytes);
      
      if (mounted) {
        setState(() {
          _tempPdfFile = tempFile;
          _pdfPath = tempFile.path;
          _isLoadingPdf = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _pdfError = 'Failed to load PDF: $e';
          _isLoadingPdf = false;
        });
      }
    }
  }

  void _cleanupTempPdf() {
    if (_tempPdfFile != null) {
      try {
        if (_tempPdfFile!.existsSync()) {
          _tempPdfFile!.deleteSync();
          print('Cleaned up temporary PDF file: ${_tempPdfFile!.path}');
        }
      } catch (e) {
        print('Error deleting temporary PDF file: $e');
      }
    }
  }

  Future<void> _downloadFile(TgFile file) async {
    bool isDialogOpen = false;
    BuildContext? dialogContext;
    try {
      String? savePath;
      if (Platform.isAndroid || Platform.isIOS) {
        final dirPath = await FilePicker.platform.getDirectoryPath(
          dialogTitle: 'Select folder to save ${file.name}',
        );
        if (dirPath != null) {
          savePath = dirPath.endsWith('/') || dirPath.endsWith('\\')
              ? '$dirPath${file.name}'
              : '$dirPath/${file.name}';
        }
      } else {
        savePath = await FilePicker.platform.saveFile(
          dialogTitle: 'Save ${file.name}',
          fileName: file.name,
        );
      }

      if (savePath != null) {
        // Show download progress dialog
        isDialogOpen = true;
        showDialog(
          context: context,
          barrierDismissible: false,
          builder: (ctx) {
            dialogContext = ctx;
            return Consumer(
              builder: (context, ref, child) {
                return AlertDialog(
                  backgroundColor: AppTheme.getSurfaceColor(context),
                  title: Text(
                    'Downloading File',
                    style: TextStyle(color: AppTheme.getTextPrimary(context)),
                  ),
                  content: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        'Saving to: ${savePath!.split(Platform.isWindows ? '\\' : '/').last}',
                        style: TextStyle(color: AppTheme.getTextSecondary(context)),
                      ),
                      const SizedBox(height: 16),
                      const LinearProgressIndicator(color: AppTheme.accentTeal),
                    ],
                  ),
                );
              },
            );
          },
        );

        await ref.read(dashboardProvider.notifier).downloadFile(file, savePath);
        
        if (mounted && isDialogOpen && dialogContext != null && dialogContext!.mounted) {
          Navigator.pop(dialogContext!); // Close progress dialog safely
          isDialogOpen = false;
        }
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('File downloaded successfully!')),
        );
      }
    } catch (e) {
      if (mounted) {
        if (isDialogOpen && dialogContext != null && dialogContext!.mounted) {
          Navigator.pop(dialogContext!); // Close dialog if open safely
          isDialogOpen = false;
        }
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Download failed: $e')),
        );
      }
    }
  }

  @override
  void dispose() {
    _videoController?.dispose();
    _audioPlayer.dispose();
    _cleanupTempPdf();
    super.dispose();
  }
  @override
  Widget build(BuildContext context) {
    final state = ref.watch(dashboardProvider);
    final file = state.files.firstWhere(
      (f) => f.id == widget.fileId,
      orElse: () => TgFile(
        id: '',
        name: 'Loading...',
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
    final appBarBg = isMedia ? Colors.black.withOpacity(0.5) : AppTheme.getSurfaceColor(context);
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
            ? const CircularProgressIndicator(color: AppTheme.accentCyan)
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
          Text(
            'Preview not supported for this file type',
            style: TextStyle(color: AppTheme.getTextPrimary(context)),
          ),
          const SizedBox(height: 24),
          ElevatedButton.icon(
            icon: const Icon(Icons.download),
            label: const Text('Download File'),
            onPressed: () => _downloadFile(file),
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
            const CircularProgressIndicator(color: AppTheme.accentTeal),
            const SizedBox(height: 16),
            Text(
              'Decrypting and loading PDF securely...',
              style: TextStyle(color: AppTheme.getTextSecondary(context)),
            ),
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
              const Icon(Icons.error_outline_rounded, size: 60, color: Colors.redAccent),
              const SizedBox(height: 16),
              Text(
                _pdfError!,
                style: const TextStyle(color: Colors.redAccent),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 24),
              ElevatedButton(
                onPressed: () => _loadPdf(file),
                child: const Text('Retry'),
              ),
            ],
          ),
        ),
      );
    }

    if (_pdfPath != null) {
      return PDFView(
        filePath: _pdfPath!,
        enableSwipe: true,
        swipeHorizontal: false,
        autoSpacing: true,
        pageFling: true,
        onError: (error) {
          setState(() {
            _pdfError = 'Error rendering PDF: $error';
          });
        },
      ).animate().fadeIn(duration: 350.ms);
    }

    return const SizedBox();
  }

  Widget _buildTextViewer(TgFile file) {
    if (_isLoadingText) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const CircularProgressIndicator(color: AppTheme.accentTeal),
            const SizedBox(height: 16),
            Text(
              'Decrypting and loading text securely...',
              style: TextStyle(color: AppTheme.getTextSecondary(context)),
            ),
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
              const Icon(Icons.error_outline_rounded, size: 60, color: Colors.redAccent),
              const SizedBox(height: 16),
              Text(
                _textError!,
                style: const TextStyle(color: Colors.redAccent),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 24),
              ElevatedButton(
                onPressed: () => _loadText(file),
                child: const Text('Retry'),
              ),
            ],
          ),
        ),
      );
    }

    if (_textContent != null) {
      final lines = _textContent!.split('\n');
      final totalLines = lines.length;
      final lineNumbers = Iterable<int>.generate(totalLines).map((e) => '${e + 1}').join('\n');
      final isDark = Theme.of(context).brightness == Brightness.dark;

      return Container(
        margin: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: isDark 
              ? const Color(0xFF131024) 
              : const Color(0xFFF8FAFC),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: AppTheme.getBorderColor(context),
            width: 1,
          ),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withOpacity(isDark ? 0.2 : 0.05),
              blurRadius: 10,
              spreadRadius: 2,
            ),
          ],
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(16),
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
                          color: AppTheme.getTextSecondary(context).withOpacity(0.4),
                          height: 1.5,
                        ),
                        textAlign: TextAlign.right,
                      ),
                      const SizedBox(width: 16),
                      // Separator line
                      VerticalDivider(
                        width: 1,
                        thickness: 1,
                        color: AppTheme.getBorderColor(context).withOpacity(0.5),
                      ),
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
      ).animate().fadeIn(duration: 350.ms).slideY(begin: 0.08, curve: Curves.easeOutQuad);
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
          return const Center(child: CircularProgressIndicator(color: AppTheme.accentTeal));
        },
        errorBuilder: (context, error, stackTrace) {
          return const Text('Failed to load image preview', style: TextStyle(color: Colors.white));
        },
      ),
    ).animate().fadeIn(duration: 300.ms).scale(
          begin: const Offset(1.05, 1.05),
          end: const Offset(1.0, 1.0),
          duration: 3.seconds,
          curve: Curves.easeOutCubic,
        );
  }

  Widget _buildVideoPlayer() {
    if (!_isVideoInitialized) {
      return const Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            CircularProgressIndicator(color: AppTheme.accentCyan),
            SizedBox(height: 16),
            Text('Buffering stream...', style: TextStyle(color: AppTheme.textSecondary)),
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
                        color: Colors.white.withOpacity(0.8),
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
          color: Colors.black.withOpacity(0.7),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Column(
            children: [
              // Slider progress
              VideoProgressIndicator(
                _videoController!,
                allowScrubbing: true,
                colors: const VideoProgressColors(
                  playedColor: AppTheme.accentTeal,
                  bufferedColor: Colors.white24,
                  backgroundColor: Colors.white12,
                ),
              ),
              const SizedBox(height: 8),

              // Action buttons & time labels
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    _formatDuration(position),
                    style: const TextStyle(color: AppTheme.textSecondary, fontSize: 12),
                  ),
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
                  Text(
                    _formatDuration(duration),
                    style: const TextStyle(color: AppTheme.textSecondary, fontSize: 12),
                  ),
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
            width: 200,
            height: 200,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: AppTheme.spaceMedium,
              border: Border.all(color: AppTheme.accentPurple, width: 4),
              boxShadow: [
                BoxShadow(
                  color: AppTheme.accentPurple.withOpacity(0.3),
                  blurRadius: 30,
                  spreadRadius: 4,
                ),
              ],
            ),
            child: const Center(
              child: Icon(Icons.music_note_rounded, size: 80, color: AppTheme.accentTeal),
            ),
          ).animate(
            target: active ? 1.0 : 0.0,
            onPlay: (controller) => controller.repeat(),
          ).rotate(duration: 10.seconds),

          const SizedBox(height: 48),

          Text(
            file.name,
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.white),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 8),
          Text(
            file.formattedSize,
            style: const TextStyle(color: AppTheme.textSecondary, fontSize: 13),
          ),

          const SizedBox(height: 24),

          // Equalizer Visualizer Spectrum
          AudioEqualizer(isPlaying: active),

          const SizedBox(height: 24),

          // Slider
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              activeTrackColor: AppTheme.accentTeal,
              inactiveTrackColor: Colors.white12,
              thumbColor: AppTheme.accentCyan,
              overlayColor: AppTheme.accentCyan.withOpacity(0.2),
              trackHeight: 4,
            ),
            child: Slider(
              min: 0.0,
              max: _audioDuration.inMilliseconds.toDouble() == 0.0
                  ? 1.0
                  : _audioDuration.inMilliseconds.toDouble(),
              value: _audioPosition.inMilliseconds.toDouble().clamp(
                    0.0,
                    _audioDuration.inMilliseconds.toDouble() == 0.0
                        ? 1.0
                        : _audioDuration.inMilliseconds.toDouble(),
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
                Text(
                  _formatDuration(_audioPosition),
                  style: const TextStyle(color: AppTheme.textSecondary, fontSize: 12),
                ),
                Text(
                  _formatDuration(_audioDuration),
                  style: const TextStyle(color: AppTheme.textSecondary, fontSize: 12),
                ),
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
                decoration: const BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: AppTheme.accentGradient,
                ),
                child: IconButton(
                  iconSize: 50,
                  icon: Icon(
                    active ? Icons.pause_rounded : Icons.play_arrow_rounded,
                    color: Colors.white,
                  ),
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

class AudioEqualizer extends StatelessWidget {
  final bool isPlaying;
  const AudioEqualizer({Key? key, required this.isPlaying}) : super(key: key);

  @override
  Widget build(BuildContext context) {
    final barCount = 18;
    return SizedBox(
      height: 48,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: List.generate(barCount, (index) {
          // Curated neon gradient colors for the equalizer
          final color = HSVColor.fromAHSV(
            1.0, 
            (200.0 + (index * 8.0)) % 360.0, // Teal to Purple spectrum
            0.8, 
            0.95
          ).toColor();

          final minHeight = 4.0;
          final maxHeight = 36.0;

          // We'll generate random target animation parameters per bar
          final randomDuration = (400 + (index * 45) % 300).ms;

          return Container(
            margin: const EdgeInsets.symmetric(horizontal: 2),
            width: 4,
            height: maxHeight,
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(2),
              boxShadow: [
                BoxShadow(
                  color: color.withOpacity(0.4),
                  blurRadius: 4,
                  spreadRadius: 1,
                ),
              ],
            ),
          ).animate(
            target: isPlaying ? 1.0 : 0.0,
            onPlay: (controller) => controller.repeat(reverse: true),
          ).custom(
            begin: minHeight / maxHeight,
            end: (minHeight + (index * 7) % (maxHeight - minHeight)) / maxHeight,
            duration: randomDuration,
            curve: Curves.easeInOut,
            builder: (context, val, child) {
              return SizedBox(
                width: 4,
                height: maxHeight * val,
                child: child,
              );
            },
          );
        }),
      ),
    );
  }
}
