int _parseInt(Object? value, int fallback) =>
    value is num ? value.toInt() : int.tryParse('$value') ?? fallback;

enum ProblemType {
  single,
  multiple,
  polling, // 投票题
  fillBlank, // 填空题
  shortAnswer, // 主观题
  judgement;

  static ProblemType fromId(int id) {
    final index = id - 1;
    if (index < 0 || index >= ProblemType.values.length) {
      throw ArgumentError('Invalid problem type id: $id');
    }
    return ProblemType.values[index];
  }

  int get id => index;

  String get label {
    switch (this) {
      case single:
        return '单选题';
      case multiple:
        return '多选题';
      case judgement:
        return '判断题';
      case fillBlank:
        return '填空题';
      case shortAnswer:
        return '主观题';
      case polling:
        return '投票题';
    }
  }
}

class Presentation {
  final String title;
  final int width;
  final int height;
  final String version;
  final List<PresentationSlide> slides;
  final int? expectedSlideCount;

  bool get hasEverySlide =>
      slides.isNotEmpty && slides.length >= (expectedSlideCount ?? 0);

  Presentation({
    required this.title,
    required this.width,
    required this.height,
    required this.version,
    required this.slides,
    this.expectedSlideCount,
  });

  static List<dynamic>? rawSlidesOf(Map<String, dynamic> json) {
    final nested = json['presentation'] is Map
        ? json['presentation'] as Map
        : null;
    final slides =
        json['slides'] ??
        json['Slides'] ??
        json['slide_list'] ??
        json['slideList'] ??
        nested?['slides'] ??
        nested?['Slides'];
    return slides is List ? slides : null;
  }

  factory Presentation.fromJson(Map<String, dynamic> json) {
    final presInfo = json['presentation'] is Map
        ? json['presentation'] as Map
        : null;
    final rawSlides = rawSlidesOf(json);

    List<PresentationSlide> slidesList = [];
    if (rawSlides is List) {
      for (final s in rawSlides) {
        if (s is Map) {
          try {
            slidesList.add(
              PresentationSlide.fromJson(Map<String, dynamic>.from(s)),
            );
          } catch (_) {}
        }
      }
    }

    final rawTitle =
        json['title'] ??
        json['name'] ??
        presInfo?['title'] ??
        presInfo?['name'] ??
        '';
    final rawWidth = json['width'] ?? presInfo?['width'] ?? 720;
    final rawHeight = json['height'] ?? presInfo?['height'] ?? 540;
    final rawVersion = json['version'] ?? presInfo?['version'] ?? '1.0';

    return Presentation(
      title: rawTitle.toString(),
      width: _parseInt(rawWidth, 720),
      height: _parseInt(rawHeight, 540),
      version: rawVersion.toString(),
      slides: slidesList,
      expectedSlideCount: json['expectedSlideCount'] is int
          ? json['expectedSlideCount'] as int
          : rawSlides?.length,
    );
  }
}

class PresentationSlide {
  final String id;
  final int index;
  final String cover;
  final String coverAlt;
  final String thumbnail;
  final List<Shape> shapes;
  final String note;
  final Problem? problem;

  PresentationSlide({
    required this.id,
    required this.index,
    required this.cover,
    required this.coverAlt,
    required this.thumbnail,
    required this.shapes,
    required this.note,
    this.problem,
  });

  factory PresentationSlide.fromJson(Map<String, dynamic> json) {
    final rawId = json['id'] ?? json['slide_id'] ?? json['slideId'] ?? '';
    final rawIndex = json['index'] ?? json['Index'] ?? 0;
    final rawCover =
        json['cover'] ??
        json['Cover'] ??
        json['cover_url'] ??
        json['image'] ??
        json['thumbnail'] ??
        '';
    final rawCoverAlt = json['coverAlt'] ?? json['cover_alt'] ?? '';
    final rawThumb = json['thumbnail'] ?? json['thumbnail_url'] ?? rawCover;

    return PresentationSlide(
      id: rawId.toString(),
      index: _parseInt(rawIndex, 0),
      cover: rawCover.toString(),
      coverAlt: rawCoverAlt.toString(),
      thumbnail: rawThumb.toString(),
      shapes:
          (json['shapes'] as List?)
              ?.map(
                (s) => s is Map
                    ? Shape.fromJson(Map<String, dynamic>.from(s))
                    : null,
              )
              .whereType<Shape>()
              .toList() ??
          [],
      note: (json['note'] ?? '').toString(),
      problem: json['problem'] is Map
          ? Problem.fromJson(Map<String, dynamic>.from(json['problem']))
          : null,
    );
  }
}

class Shape {
  final String? text;
  final Fill fill;
  final Line line;
  final double width;
  final double height;
  final double left;
  final double top;
  final double rotation;
  final int zOrderPosition;
  final int pptShapeId;
  final int pptShapeType;

  Shape({
    this.text,
    required this.fill,
    required this.line,
    required this.width,
    required this.height,
    required this.left,
    required this.top,
    required this.rotation,
    required this.zOrderPosition,
    required this.pptShapeId,
    required this.pptShapeType,
  });

  factory Shape.fromJson(Map<String, dynamic> json) {
    return Shape(
      text: json['Text'],
      fill: Fill.fromJson(json['Fill'] ?? {}),
      line: Line.fromJson(json['Line'] ?? {}),
      width: (json['Width'] ?? 0).toDouble(),
      height: (json['Height'] ?? 0).toDouble(),
      left: (json['Left'] ?? 0).toDouble(),
      top: (json['Top'] ?? 0).toDouble(),
      rotation: (json['Rotation'] ?? 0).toDouble(),
      zOrderPosition: json['ZOrderPosition'] ?? 0,
      pptShapeId: json['PPTShapeId'] ?? 0,
      pptShapeType: json['PPTShapeType'] ?? 0,
    );
  }
}

class Fill {
  final String backColor;
  final double transparency;
  final bool visible;

  Fill({
    required this.backColor,
    required this.transparency,
    required this.visible,
  });

  factory Fill.fromJson(Map<String, dynamic> json) {
    return Fill(
      backColor: json['BackColor'] ?? '#FFFFFF',
      transparency: (json['Transparency'] ?? 0).toDouble(),
      visible: json['Visble'] ?? false,
    );
  }
}

class Line {
  final String dashStyle;
  final String backColor;
  final bool visible;
  final double weight;

  Line({
    required this.dashStyle,
    required this.backColor,
    required this.visible,
    required this.weight,
  });

  factory Line.fromJson(Map<String, dynamic> json) {
    return Line(
      dashStyle: json['DashStyle'] ?? 'msoLineSolid',
      backColor: json['BackColor'] ?? '#000000',
      visible: json['Visble'] ?? false,
      weight: (json['Weight'] ?? 0).toDouble(),
    );
  }
}

class Problem {
  final String problemId;
  final int problemType;
  final String body;
  final int score;
  final String remark;
  final List<dynamic> answers;
  final bool hasRemark;
  final List<ProblemOption>? options;
  final int? pollingCount;
  final int? dt;
  final List<ProblemBlank> blanks;

  Problem({
    required this.problemId,
    required this.problemType,
    required this.body,
    required this.score,
    required this.remark,
    required this.answers,
    required this.hasRemark,
    this.options,
    this.pollingCount,
    this.dt,
    this.blanks = const [],
  });

  factory Problem.fromJson(Map<String, dynamic> json) {
    return Problem(
      problemId: json['problemId'] ?? '',
      problemType: json['problemType'] ?? 0,
      body: json['body'] ?? '',
      score: json['score'] ?? 0,
      remark: json['remark'] ?? '',
      answers: json['answers'] ?? [],
      hasRemark: json['hasRemark'] ?? false,
      options: (json['options'] as List?)
          ?.map((o) => ProblemOption.fromJson(o))
          .toList(),
      pollingCount: json['pollingCount'],
      dt: json['dt'],
      blanks:
          (json['blanks'] as List?)
              ?.map((b) => ProblemBlank.fromJson(b))
              .toList() ??
          [],
    );
  }

  /// 优先采用服务端空位数量，旧课件仍兼容题干标记。
  int get blankCount => blanks.isNotEmpty
      ? blanks.length
      : RegExp(r'\[填空\d*\]').allMatches(body).length;

  Problem copyWith({int? dt}) {
    return Problem(
      problemId: problemId,
      problemType: problemType,
      body: body,
      score: score,
      remark: remark,
      answers: answers,
      hasRemark: hasRemark,
      options: options,
      pollingCount: pollingCount,
      dt: dt ?? this.dt,
      blanks: blanks,
    );
  }
}

class ProblemBlank {
  final int num;
  final int score;
  final List<String> answers;
  final bool caseSensitive;
  final bool fuzzyMatch;

  ProblemBlank({
    required this.num,
    required this.score,
    required this.answers,
    required this.caseSensitive,
    required this.fuzzyMatch,
  });

  factory ProblemBlank.fromJson(Map<String, dynamic> json) {
    return ProblemBlank(
      num: _parseInt(json['num'], 0),
      score: _parseInt(json['score'], 0),
      answers:
          (json['answers'] as List?)?.map((a) => a.toString()).toList() ?? [],
      caseSensitive: json['caseSensitive'] ?? false,
      fuzzyMatch: json['fuzzyMatch'] ?? false,
    );
  }
}

class ProblemOption {
  final String key;
  final String value;

  ProblemOption({required this.key, required this.value});

  factory ProblemOption.fromJson(Map<String, dynamic> json) {
    return ProblemOption(key: json['key'] ?? '', value: json['value'] ?? '');
  }
}
