import 'dart:convert';
import 'dart:io';

import 'package:lumina_read/core/sources/source_pack_pipeline.dart';
import 'package:path/path.dart' as p;

/// Lumina Read v1.7.0+15 M5 rule adaptation & source-pack CLI.
///
/// Usage:
///   `dart run tool/source_pack.dart --input <file> --output <dir> [--dry-run] [--mode share|private] [--license <spdx>] [--help]`
///
/// Exit codes:
///   0 - Success
///   2 - CLI argument / usage error
///   3 - Input file error, malformed payload, or zero valid sources
Future<void> main(List<String> args) async {
  if (args.isEmpty || args.contains('--help') || args.contains('-h')) {
    _printUsage(stdout);
    exitCode = 0;
    return;
  }

  String? inputPath;
  String? outputDir;
  var dryRun = false;
  var mode = SourcePackExportMode.share;
  var license = 'UNSPECIFIED';

  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    switch (arg) {
      case '--input':
      case '-i':
        if (i + 1 >= args.length) {
          stderr.writeln('错误：--input 缺少文件路径参数');
          _printUsage(stderr);
          exitCode = 2;
          return;
        }
        inputPath = args[++i];
      case '--output':
      case '-o':
        if (i + 1 >= args.length) {
          stderr.writeln('错误：--output 缺少输出目录参数');
          _printUsage(stderr);
          exitCode = 2;
          return;
        }
        outputDir = args[++i];
      case '--dry-run':
        dryRun = true;
      case '--mode':
        if (i + 1 >= args.length) {
          stderr.writeln('错误：--mode 缺少参数（share 或 private）');
          exitCode = 2;
          return;
        }
        final parsed = SourcePackExportMode.tryParse(args[++i]);
        if (parsed == null) {
          stderr.writeln('错误：无效的 --mode，必须为 share 或 private');
          exitCode = 2;
          return;
        }
        mode = parsed;
      case '--license':
        if (i + 1 >= args.length) {
          stderr.writeln('错误：--license 缺少许可声明');
          exitCode = 2;
          return;
        }
        license = args[++i];
      default:
        stderr.writeln('错误：无法识别的参数 $arg');
        _printUsage(stderr);
        exitCode = 2;
        return;
    }
  }

  if (inputPath == null || inputPath.trim().isEmpty) {
    stderr.writeln('错误：必须提供 --input <文件路径>');
    _printUsage(stderr);
    exitCode = 2;
    return;
  }
  if (!dryRun && (outputDir == null || outputDir.trim().isEmpty)) {
    stderr.writeln('错误：正式运行必须提供独立的 --output <输出目录>（或使用 --dry-run 预览）');
    exitCode = 2;
    return;
  }

  final inputFile = File(inputPath);
  if (!await inputFile.exists()) {
    stderr.writeln('错误：输入文件不存在：$inputPath');
    exitCode = 3;
    return;
  }

  late final String rawInput;
  try {
    rawInput = await inputFile.readAsString();
  } catch (e) {
    stderr.writeln('错误：读取输入文件失败：$e');
    exitCode = 3;
    return;
  }

  late final SourcePackPipelineResult result;
  try {
    result = await SourcePackPipeline.run(
      rawInput: rawInput,
      inputLabel: p.basename(inputPath),
      license: license,
      mode: mode,
      dryRun: dryRun,
    );
  } catch (e) {
    stderr.writeln('错误：解析或规范化失败：$e');
    exitCode = 3;
    return;
  }

  if (result.validCount == 0) {
    stderr.writeln(
      '错误：未识别到有效书源（total=${result.totalInput}, invalid=${result.invalidCount}）',
    );
    exitCode = 3;
    return;
  }

  const encoder = JsonEncoder.withIndent('  ');
  if (dryRun) {
    stdout.writeln(encoder.convert(result.toReportJson()));
    exitCode = 0;
    return;
  }

  // Never overwrite the original input file.
  final outDirectory = Directory(outputDir!);
  final resolvedInput = p.canonicalize(inputFile.path);
  final outSourcesName = mode == SourcePackExportMode.share
      ? 'sources.share.json'
      : 'sources.private.json';
  final outSourcesFile = File(p.join(outDirectory.path, outSourcesName));
  final outReportFile = File(p.join(outDirectory.path, 'report.json'));
  if (p.canonicalize(outSourcesFile.path) == resolvedInput ||
      p.canonicalize(outReportFile.path) == resolvedInput) {
    stderr.writeln('错误：输出路径禁止覆盖原始输入文件');
    exitCode = 2;
    return;
  }

  await outDirectory.create(recursive: true);
  await outSourcesFile.writeAsString(encoder.convert(result.exportedSources));
  await outReportFile.writeAsString(encoder.convert(result.toReportJson()));

  stdout.writeln(
    'source_pack v${result.toolVersion} 完成 [${mode.id}]：'
    'total=${result.totalInput}, valid=${result.validCount}, '
    'exported=${result.exportedCount}, dup=${result.duplicateCount}, '
    'conflict=${result.conflictCount}, invalid=${result.invalidCount}, '
    'shareExcluded=${result.shareExcludedCount}\n'
    '输出：${outSourcesFile.path}\n'
    '报告：${outReportFile.path}',
  );
  exitCode = 0;
}

void _printUsage(IOSink sink) {
  sink.writeln('''
Lumina Read 书源包规则适配工具 (v$sourcePackToolVersion)

用法:
  dart run tool/source_pack.dart --input <文件> --output <独立目录> [选项]

选项:
  -i, --input <path>      输入书源包文件（支持 JSON 数组/对象、Base64+Zlib 文本）
  -o, --output <dir>      独立输出目录（不会覆盖输入文件或应用书库）
      --dry-run           仅本地解析、规范化并打印 JSON 报告，不写磁盘
      --mode <mode>       导出模式：share（公开分享，自动剔除凭据/脚本，默认）或 private（私有备份）
      --license <spdx>    记录样本来源许可标识（默认 UNSPECIFIED）
  -h, --help              显示此帮助信息

退出码:
  0  成功
  2  命令行参数错误或输出路径非法
  3  输入不可读、格式错误或无有效书源
''');
}
