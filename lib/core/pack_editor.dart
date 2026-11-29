import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha1;
import 'package:image/image.dart' as img;

import 'package:path/path.dart' as p;

import 'animation_detector.dart';
import 'file_search.dart';
import 'itch_media.dart';
import 'material_sets.dart';
import 'model_formats.dart';
import 'natural_order.dart';
import 'preview_picker.dart';
import 'sidecar.dart';
import 'type_classifier.dart';

export 'natural_order.dart' show naturalCompare;

/// What the detail view shows for one pack, gathered off the UI thread.
class PackContents {
  const PackContents({
    required this.images,
    required this.audio,
    this.models = const [],
    this.materials = const [],
    required this.other,
    required this.detected,
    required this.sizes,
    required this.sidecar,
    this.itchMedia = const [],
  });

  /// Paths relative to the pack, sorted. [images] leaves out the files
  /// shown as animations ([shownDetected]): one file is listed in one tab.
  final List<String> images;
  final List<String> audio;

  /// 3D model files whose model has a format the app can draw (every
  /// format of it, [groupModelFormats] makes the cards); models in
  /// unreadable formats only are listed in [other].
  final List<String> models;

  /// PBR materials ([groupMaterials]); their maps, previews and tool files
  /// are in no other list.
  final List<MaterialSet> materials;
  final List<String> other;

  /// Animations as detected, before sidecar overrides.
  final List<SpriteAnim> detected;
  final Map<String, int> sizes;
  final PackSidecar? sidecar;

  /// The pack's `_itch` images (cover, screenshots), sorted: metadata, in no
  /// tab and no folder group; only the header carousel and the preview
  /// choice ([previewable]) see them. They pass through [within],
  /// [matching] and [only] unchanged.
  final List<String> itchMedia;

  /// Only what lies under [folder] (pack-relative, no trailing slash).
  PackContents within(String folder) {
    final prefix = '$folder/';
    List<String> under(List<String> l) => [
      for (final f in l)
        if (f.startsWith(prefix)) f,
    ];
    return PackContents(
      images: under(images),
      audio: under(audio),
      models: under(models),
      materials: [
        for (final m in materials)
          if (m.key.startsWith(prefix)) m,
      ],
      other: under(other),
      detected: [
        for (final a in detected)
          if (a.path.startsWith(prefix)) a,
      ],
      sizes: sizes,
      sidecar: sidecar,
      itchMedia: itchMedia,
    );
  }

  /// No file in any tab.
  bool get isEmpty =>
      images.isEmpty &&
      audio.isEmpty &&
      models.isEmpty &&
      materials.isEmpty &&
      other.isEmpty &&
      detected.isEmpty;

  /// Only files matching a search ([fileMatches]).
  PackContents matching(List<String> words, {bool infix = false}) {
    bool hit(String rel) => fileMatches(rel, words, infix: infix);
    List<String> keep(List<String> l) => [
      for (final f in l)
        if (hit(f)) f,
    ];
    return PackContents(
      images: keep(images),
      audio: keep(audio),
      models: keep(models),
      materials: [
        for (final m in materials)
          if (materialMatches(m, words, infix: infix)) m,
      ],
      other: keep(other),
      detected: [
        for (final a in detected)
          if (hit(a.path)) a,
      ],
      sizes: sizes,
      sidecar: sidecar,
      itchMedia: itchMedia,
    );
  }

  /// Only the files in [keep] (the starred ones).
  PackContents only(Set<String> keep) {
    List<String> kept(List<String> l) => [
      for (final f in l)
        if (keep.contains(f)) f,
    ];
    return PackContents(
      images: kept(images),
      audio: kept(audio),
      models: kept(models),
      materials: [
        for (final m in materials)
          if (keep.contains(m.key)) m,
      ],
      other: kept(other),
      detected: [
        for (final a in detected)
          if (keep.contains(a.path)) a,
      ],
      sizes: sizes,
      sidecar: sidecar,
      itchMedia: itchMedia,
    );
  }

  bool _hidden(SpriteAnim a) => isNotAnimation(sidecar?.animations[a.path]);

  /// [detected] minus the files marked "Not an animation"; parallel to
  /// [animations].
  List<SpriteAnim> get shownDetected => [
    for (final a in detected)
      if (!_hidden(a)) a,
  ];

  /// Detected animations the user marked "Not an animation"; they show in
  /// the Images tab only.
  List<SpriteAnim> get hiddenAnimations => [
    for (final a in detected)
      if (_hidden(a)) a,
  ];

  /// [shownDetected] with the sidecar's overrides applied.
  List<SpriteAnim> get animations => [
    for (final a in shownDetected)
      applyOverride(a, sidecar?.animations[a.path]),
  ];

  /// [animations] by file, for drawing a preview that is one.
  Map<String, SpriteAnim> get animationsByPath => {
    for (final a in animations) a.path: a,
  };

  /// Every file that can be a preview: [images], the `_itch` images and
  /// the animations (which [images] leaves out), sorted.
  List<String> get previewable =>
      [...images, ...itchMedia, for (final a in shownDetected) a.path]
        ..sort(naturalCompare);

  /// The previews the user chose (sidecar `previews`) that still exist, in
  /// their order; empty when none were chosen.
  List<String> get chosenPreviews {
    final chosen = sidecar?.previews ?? const <String>[];
    if (chosen.isEmpty) return const [];
    final present = previewable.toSet();
    return [
      for (final f in chosen)
        if (present.contains(f)) f,
    ];
  }

  /// Images worth flipping through at the top of the page and in the
  /// viewer opened from it: the previews the user chose, else the tile
  /// preview first, then the pack's preview candidates
  /// ([previewCandidates]), at most [limit].
  ///
  /// Animations count too (animated GIF mockups), although [images] leaves
  /// them out.
  List<String> carousel(String? preview, {int limit = 100}) {
    final chosen = chosenPreviews;
    if (chosen.isNotEmpty) return chosen.take(limit).toList();
    return [
      ?preview,
      ...previewCandidates(previewable).where((f) => f != preview),
    ].take(limit).toList();
  }
}

/// Splits [files] into images / audio / models / other and detects animations,
/// applying the sidecar's overrides. Pure Dart; run it in an isolate.
PackContents loadPackContents(String packPath, List<(String, int)> files) =>
    loadPackContentsCached(packPath, files).contents;

/// Bump when [detectAnimations] changes what it finds, so cached results
/// ([AnimCache]) are detected again.
const animDetectorVersion = 1;

/// Animations detected in a pack, stored in the index (M94): valid while
/// [signature] equals [animationSignature] of the pack.
typedef AnimCache = ({String signature, String json});

/// What [detectAnimations] depends on, hashed: the images with their sizes,
/// the atlases, the pack's own "Make animation…" files, whether the pack
/// path asks for pixel scans, and [animDetectorVersion]. Edits of fps,
/// frame size or "Not an animation" are applied after detection, so they
/// keep the cache.
String animationSignature({
  required String packPath,
  required List<String> images,
  required Map<String, int> sizes,
  required Set<String> atlases,
  required Set<String> manual,
}) {
  final b = StringBuffer()
    ..writeln('v$animDetectorVersion')
    ..writeln(worthPixelScan(packPath));
  for (final rel in images) {
    b.writeln('$rel\t${sizes[rel]}');
  }
  b.writeln('--atlases');
  for (final rel in atlases.toList()..sort()) {
    b.writeln(rel);
  }
  b.writeln('--manual');
  for (final rel in manual.toList()..sort()) {
    b.writeln(rel);
  }
  return sha1.convert(utf8.encode(b.toString())).toString();
}

/// [loadPackContents], skipping animation detection when [cached] still
/// matches; `fresh` is the new cache entry when detection ran (null on a
/// hit).
/// A pack's files sorted into kinds, with what animation detection depends
/// on and its [animationSignature].
typedef _Sorted = ({
  PackSidecar? sidecar,
  List<String> itchMedia,
  List<MaterialSet> materials,
  List<String> images,
  List<String> audio,
  List<String> models,
  List<String> other,
  Map<String, int> sizes,
  Set<String> manual,
  Set<String> atlases,
  String signature,
});

_Sorted _sortFiles(String packPath, List<(String, int)> files) {
  final sidecar = PackSidecar.read(packPath);
  final images = <String>[], audio = <String>[], other = <String>[];
  final models = <String>[];
  // `_itch` is metadata: its pictures feed the carousel only, the rest of
  // it nothing.
  final itchMedia = <String>[
    for (final (rel, _) in files)
      if (isItchMedia(rel) &&
          previewExts.contains(
            p.extension(rel).toLowerCase().replaceFirst('.', ''),
          ))
        rel,
  ]..sort(naturalCompare);
  final content = [
    for (final f in files)
      if (!isItchMedia(f.$1)) f,
  ];
  final (materials, rest) = groupMaterials([
    for (final (rel, _) in content) rel,
  ], mtlx: readMtlxFiles(packPath, content));
  for (final rel in rest) {
    final ext = p.extension(rel).toLowerCase().replaceFirst('.', '');
    // Only formats the engine decodes count as images; PSD/Aseprite
    // sources are listed with the other files.
    if (previewExts.contains(ext)) {
      images.add(rel);
    } else if (audioExts.contains(ext)) {
      audio.add(rel);
    } else if (modelExts.contains(ext)) {
      models.add(rel);
    } else {
      other.add(rel);
    }
  }
  // A model with no format the app can draw stays an "other file".
  final drawable = <String>[];
  for (final m in groupModelFormats(models)) {
    (m.readable.isEmpty ? other : drawable).addAll(m.files);
  }
  // Effect packs often hold grids with no size hints; a few full decodes
  // find them by their transparent gaps. Files with an animation word get
  // the same check, and their strips a check of the frame width.
  images.sort();
  final sizes = {for (final (rel, size) in files) rel: size};
  final manual = manualAnimations(sidecar?.animations ?? const {});
  final atlases = atlasImages([for (final (rel, _) in content) rel]);
  final signature = animationSignature(
    packPath: packPath,
    images: images,
    sizes: sizes,
    atlases: atlases,
    manual: manual,
  );
  return (
    sidecar: sidecar,
    itchMedia: itchMedia,
    materials: materials,
    images: images,
    audio: audio,
    models: drawable,
    other: other,
    sizes: sizes,
    manual: manual,
    atlases: atlases,
    signature: signature,
  );
}

/// The animations a pack's Animations tab shows (overrides applied, "Not
/// an animation" left out), by file, read from [cached] alone (M97): null
/// when [cached] no longer matches the pack's files. Never decodes an
/// image; reads the sidecar (and `.mtlx` files, as a page does).
Map<String, SpriteAnim>? cachedAnimations(
  String packPath,
  List<(String, int)> files,
  AnimCache cached,
) {
  final sorted = _sortFiles(packPath, files);
  if (sorted.signature != cached.signature) return null;
  final overrides = sorted.sidecar?.animations ?? const {};
  return {
    for (final j in jsonDecode(cached.json) as List)
      if (SpriteAnim.fromJson(j as Map<String, Object?>) case final a
          when !isNotAnimation(overrides[a.path]))
        a.path: applyOverride(a, overrides[a.path]),
  };
}

({PackContents contents, AnimCache? fresh}) loadPackContentsCached(
  String packPath,
  List<(String, int)> files, {
  AnimCache? cached,
}) {
  final (
    :sidecar,
    :itchMedia,
    :materials,
    :images,
    :audio,
    :models,
    :other,
    :sizes,
    :manual,
    :atlases,
    :signature,
  ) = _sortFiles(
    packPath,
    files,
  );
  final List<SpriteAnim> detected;
  AnimCache? fresh;
  if (cached != null && cached.signature == signature) {
    detected = [
      for (final j in jsonDecode(cached.json) as List)
        SpriteAnim.fromJson(j as Map<String, Object?>),
    ];
  } else {
    detected = detectAnimations(
      packPath,
      images,
      manual: manual,
      maxPixelScans: worthPixelScan(packPath) ? 24 : 0,
      maxWordScans: detailWordScans,
      atlases: atlases,
    );
    fresh = (
      signature: signature,
      json: jsonEncode([for (final a in detected) a.toJson()]),
    );
  }
  // An animation is listed in the Animations tab only; "Not an animation"
  // brings it back here.
  final animated = {
    for (final a in detected)
      if (!isNotAnimation(sidecar?.animations[a.path])) a.path,
  };
  final contents = PackContents(
    images: [
      for (final f in images)
        if (!animated.contains(f)) f,
    ],
    audio: audio..sort(),
    models: models..sort(),
    materials: [
      for (final m in materials)
        m.resolution == null
            ? m.withResolution(colorMapResolution(packPath, m))
            : m,
    ],
    other: other..sort(),
    detected: detected,
    sizes: sizes,
    sidecar: sidecar,
    itchMedia: itchMedia,
  );
  return (contents: contents, fresh: fresh);
}

/// Whether material [m] matches a search: by its name, or by a map's role
/// (`roughness`) or file.
bool materialMatches(MaterialSet m, List<String> words, {bool infix = false}) {
  if (words.isEmpty) return true;
  final text = [
    m.key,
    materialTitle(m.name),
    for (final map in m.maps) map.role.label,
    ...m.files,
  ].join(' ');
  return fileMatches(text, words, infix: infix);
}

/// The text of each `.mtlx` in [files] (under 1 MiB), by path.
Map<String, String> readMtlxFiles(String packPath, List<(String, int)> files) {
  final out = <String, String>{};
  for (final (rel, size) in files) {
    if (!rel.toLowerCase().endsWith('.mtlx') || size > 1 << 20) continue;
    try {
      out[rel] = File(p.join(packPath, rel)).readAsStringSync();
    } on FileSystemException {
      // Unreadable: suffixes decide.
    }
  }
  return out;
}

/// `1K`, `2K`… from the width of [m]'s Color map (PNG / GIF headers only),
/// or `512 px` below 1K; null when unknown.
String? colorMapResolution(String packPath, MaterialSet m) {
  final color = m.color ?? m.maps.first.path;
  final size = readImageSize(p.join(packPath, color));
  if (size == null) return null;
  final w = math.max(size.$1, size.$2);
  return w >= 1024 ? '${(w / 1024).round()}K' : '$w px';
}

/// Writes user edits to `asset_pack.json`, creating it when missing and
/// keeping every other key. A null argument leaves that field alone; an
/// empty [title] clears the custom title.
PackSidecar updatePackSidecar(
  String packPath, {
  String? title,
  List<String>? types,
  List<String>? tags,
}) {
  final old = PackSidecar.read(packPath) ?? const PackSidecar();
  final cleared = title != null && title.trim().isEmpty;
  final next = PackSidecar(
    title: cleared ? null : (title?.trim() ?? old.title),
    types: types ?? old.types,
    tags: tags ?? old.tags,
    source: old.source,
    sourcePath: old.sourcePath,
    itchGameId: old.itchGameId,
    itchUrl: old.itchUrl,
    previews: old.previews,
    notes: old.notes,
    usedIn: old.usedIn,
    animations: old.animations,
    favorite: old.favorite,
    favoriteFiles: old.favoriteFiles,
    layout: old.layout,
    extra: old.extra,
  );
  next.write(packPath);
  return next;
}

/// Saves the previews the user chose, in order (the first is the tile
/// cover); an empty list goes back to picking them automatically. Keeps
/// every other key; returns the new sidecar.
/// One pack or a bundle of packs (M95): "Merge into one pack" and "Split
/// into packs" save it; a rescan then shows the folder that way. Files
/// never move, and each pack keeps its own `asset_pack.json`, so either can
/// be undone.
PackSidecar setPackLayout(String packPath, PackLayout layout) {
  final next = (PackSidecar.read(packPath) ?? const PackSidecar()).copyWith(
    layout: layout,
  );
  next.write(packPath);
  return next;
}

PackSidecar savePreviews(String packPath, List<String> previews) {
  final old = PackSidecar.read(packPath) ?? const PackSidecar();
  final next = PackSidecar.fromJson({
    ...old.toJson()..remove('previews'),
    if (previews.isNotEmpty)
      'previews': [
        ...{...previews},
      ],
  });
  next.write(packPath);
  return next;
}

/// Saves (or with a null [anim], removes) the animation override for one
/// file. Only fields that differ from [detected] are stored.
///
/// [manual] (or an existing `manual` mark) keeps `"manual": true`, so an
/// image made into an animation by hand stays one; resetting ([anim] null)
/// turns it back into a plain image.
PackSidecar saveAnimationOverride(
  String packPath,
  SpriteAnim detected,
  SpriteAnim? anim, {
  bool manual = false,
}) {
  final old = PackSidecar.read(packPath) ?? const PackSidecar();
  final previous = old.animations[detected.path];
  final keepManual = manual || (previous is Map && previous['manual'] == true);
  final animations = {...old.animations}..remove(detected.path);
  if (anim != null) {
    // With a total frame count the width usually follows from it, so
    // `frame_w` is left out, unless re-slicing by the count lands on another
    // grid (26×36 cells, 48 of 96 used, would come back as 52×36).
    final byCount = applyOverride(detected, {
      if (anim.frameH != detected.frameH) 'frame_h': anim.frameH,
      'frames': ?anim.frameTotal,
    });
    final widthFollows =
        anim.frameTotal != null &&
        byCount.frameW == anim.frameW &&
        byCount.cols == anim.cols &&
        byCount.rows == anim.rows &&
        byCount.frameTotal == anim.frameTotal;
    final o = <String, Object?>{
      if (keepManual) 'manual': true,
      if (anim.frameTotal != null
          ? !widthFollows
          : anim.frameW != detected.frameW)
        'frame_w': anim.frameW,
      if (anim.frameH != detected.frameH) 'frame_h': anim.frameH,
      if (anim.fps != SpriteAnim.defaultFps) 'fps': anim.fps,
      'frames': ?anim.frameTotal,
      // Detection plays every row, so only a single row is saved.
      if (anim.playRow >= 0) 'rows': anim.playRow + 1,
      if (anim.zoom != detected.zoom) 'zoom': ?anim.zoom,
    };
    if (o.isNotEmpty) animations[detected.path] = o;
  }
  final next = old.copyWith(animations: animations);
  next.write(packPath);
  return next;
}

/// Marks [rel] as not an animation (`animations: {"<rel>": false}`), or
/// with [hidden] false removes that mark (like "Reset to detected").
PackSidecar setNotAnimation(String packPath, String rel, {bool hidden = true}) {
  final old = PackSidecar.read(packPath) ?? const PackSidecar();
  final animations = {...old.animations}..remove(rel);
  if (hidden) animations[rel] = false;
  final next = old.copyWith(animations: animations);
  next.write(packPath);
  return next;
}

/// True when [packPath] still exists; the detail view checks before
/// writing so a vanished folder isn't recreated by a sidecar write.
bool packExists(String packPath) => Directory(packPath).existsSync();

/// Stars or unstars the pack (`favorite`), keeping every other key.
PackSidecar setFavoritePack(String packPath, {required bool favorite}) {
  final old = PackSidecar.read(packPath) ?? const PackSidecar();
  final next = old.copyWith(favorite: favorite);
  next.write(packPath);
  return next;
}

/// Stars or unstars one file ([rel], relative to the pack) in
/// `favorite_files`, keeping every other key; the list stays sorted.
PackSidecar setFavoriteFile(
  String packPath,
  String rel, {
  required bool favorite,
}) {
  final old = PackSidecar.read(packPath) ?? const PackSidecar();
  final files = {...old.favoriteFiles}..remove(rel);
  if (favorite) files.add(rel);
  final next = old.copyWith(favoriteFiles: files.toList()..sort());
  next.write(packPath);
  return next;
}

/// Adds or removes [game] from the pack's `used_in` list.
PackSidecar setUsedIn(String packPath, String game, {required bool used}) {
  final old = PackSidecar.read(packPath) ?? const PackSidecar();
  final games = [...old.usedIn]..remove(game);
  if (used) games.add(game);
  final next = old.copyWith(usedIn: games);
  next.write(packPath);
  return next;
}

/// Updates URL / license / credit wording in an author folder's
/// `ASSET_AUTHOR.txt`. The name stays: it is the folder name.
AuthorInfo? updateAuthorInfo(
  String authorDir, {
  String? url,
  String? license,
  String? credit,
  String? attribution,
}) {
  final path = p.join(authorDir, authorFileName);
  final old = AuthorInfo.read(path) ?? AuthorInfo(user: p.basename(authorDir));
  final next = old.copyWith(
    url: url,
    license: license,
    credit: credit,
    attribution: attribution,
  );
  next.write(authorDir);
  return next;
}

/// The file "Combine into animation" writes for [rels]: `<folder>_animation.png`
/// in the first file's folder, or `animation.png` at the pack root. With
/// [unique], a number is added while the name is in [taken].
String combinedName(
  List<String> rels, {
  Set<String> taken = const {},
  bool unique = false,
}) {
  final first = ([...rels]..sort(naturalCompare)).first;
  final folder = p.posix.dirname(first);
  final stem = folder == '.'
      ? 'animation'
      : '${p.posix.basename(folder)}_animation';
  String at(String name) => folder == '.' ? name : p.posix.join(folder, name);
  var out = at('$stem.png');
  for (var i = 2; unique && taken.contains(out); i++) {
    out = at('${stem}_$i.png');
  }
  return out;
}

/// A strip built by [buildCombinedStrip], not written anywhere yet.
typedef CombinedStripImage = ({
  Uint8List png,
  int frameW,
  int frameH,
  int frames,
});

/// What [combineFrames] wrote.
typedef CombinedStrip = ({String path, int frameW, int frameH, int frames});

/// Stacks the images [rels] (natural order) left to right into one PNG, in
/// memory. Frames of different sizes are centred in the largest frame size.
/// Pure Dart; see [buildCombinedStripInBackground].
CombinedStripImage buildCombinedStrip(String packPath, List<String> rels) {
  final ordered = [...rels]..sort(naturalCompare);
  final frames = <img.Image>[];
  for (final rel in ordered) {
    final decoded = img.decodeImage(
      File(p.join(packPath, rel)).readAsBytesSync(),
    );
    if (decoded == null) throw FormatException('Not an image: $rel');
    // 8-bit RGBA: palette and 1/2/4/16-bit PNGs keep their own format
    // under a plain `convert(numChannels: 4)`, and compositing then copies
    // raw values (15 for white in a 4-bit file) into the 8-bit strip.
    frames.add(decoded.convert(format: img.Format.uint8, numChannels: 4));
  }
  if (frames.length < 2) throw ArgumentError('Need at least 2 images');
  final fw = frames.map((f) => f.width).reduce(math.max);
  final fh = frames.map((f) => f.height).reduce(math.max);
  final strip = img.Image(
    width: fw * frames.length,
    height: fh,
    numChannels: 4,
  );
  for (var i = 0; i < frames.length; i++) {
    final f = frames[i];
    img.compositeImage(
      strip,
      f,
      dstX: i * fw + (fw - f.width) ~/ 2,
      dstY: (fh - f.height) ~/ 2,
      blend: img.BlendMode.direct,
    );
  }
  return (
    png: img.encodePng(strip),
    frameW: fw,
    frameH: fh,
    frames: frames.length,
  );
}

/// [buildCombinedStrip] in an isolate.
Future<CombinedStripImage> buildCombinedStripInBackground(
  String packPath,
  List<String> rels,
) => Isolate.run(() => buildCombinedStrip(packPath, rels));

/// Writes a combined strip ([png]) to [anim]'s path and records it in the
/// sidecar as a `manual` animation with [anim]'s settings. [detected] is the
/// strip as built; its frame size is always stored, since detection alone
/// would guess square frames.
PackSidecar saveCombinedStrip(
  String packPath,
  Uint8List png,
  SpriteAnim detected,
  SpriteAnim anim,
) {
  File(p.join(packPath, anim.path))
    ..parent.createSync(recursive: true)
    ..writeAsBytesSync(png);
  final saved = saveAnimationOverride(packPath, detected, anim, manual: true);
  final entry = <String, Object?>{
    ...?(saved.animations[anim.path] as Map?)?.cast<String, Object?>(),
    'manual': true,
  };
  if (anim.frameTotal == null) entry.putIfAbsent('frame_w', () => anim.frameW);
  entry.putIfAbsent('frame_h', () => anim.frameH);
  final next = saved.copyWith(
    animations: {...saved.animations, anim.path: entry},
  );
  next.write(packPath);
  return next;
}

/// Builds the strip for [rels] and writes it at [outRel] right away (see
/// [saveCombinedStrip]); the UI shows it first and writes on Save. The
/// frame files stay.
CombinedStrip combineFrames(String packPath, List<String> rels, String outRel) {
  final built = buildCombinedStrip(packPath, rels);
  final anim = SpriteAnim(
    path: outRel,
    kind: AnimKind.sheet,
    frameW: built.frameW,
    frameH: built.frameH,
    cols: built.frames,
  );
  saveCombinedStrip(packPath, built.png, anim, anim);
  return (
    path: outRel,
    frameW: built.frameW,
    frameH: built.frameH,
    frames: built.frames,
  );
}
