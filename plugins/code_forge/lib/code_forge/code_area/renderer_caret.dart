part of '../code_area.dart';

class _MatchScrollActivity extends DrivenScrollActivity {
  _MatchScrollActivity(
    ScrollPositionWithSingleContext super.position, {
    required super.to,
    required super.duration,
    required super.curve,
    required this.isCurrent,
  }) : super(from: position.pixels, vsync: position.context.vsync);

  final bool Function() isCurrent;

  // Only the active scroll can tick. A drag or a newer search replaces it.
  @override
  bool applyMoveTo(double value) => isCurrent() && super.applyMoveTo(value);
}

extension _RendererCaret on _CodeFieldRenderer {
  void _publishCaretRect() {
    if (!vscrollController.hasClients || !hscrollController.hasClients) return;
    final caret = _getCaretInfo();
    final rect = Rect.fromLTWH(
      caret.offset.dx + _textLeft,
      caret.offset.dy + (innerPadding?.top ?? 0) - vscrollController.offset,
      0,
      caret.height,
    );
    final visible =
        rect.left >= _gutterWidth &&
        rect.left <= hscrollController.position.viewportDimension &&
        rect.top >= 0 &&
        rect.bottom <= vscrollController.position.viewportDimension;
    caretRectNotifier.value = visible ? rect : null;
  }

  void _ensureCaretVisible() {
    if (!vscrollController.hasClients || !hscrollController.hasClients) return;

    final caretInfo = _getCaretInfo();
    final caretX = caretInfo.offset.dx + _textLeft;
    final caretY = caretInfo.offset.dy + (innerPadding?.top ?? 0);
    final caretHeight = caretInfo.height;
    final vScrollOffset = vscrollController.offset;
    final hScrollOffset = hscrollController.offset;
    final viewportHeight =
        vscrollController.position.viewportDimension -
        (innerPadding?.bottom ?? 0);
    final viewportWidth =
        hscrollController.position.viewportDimension -
        (innerPadding?.right ?? 0);
    if (caretY >= 0 && caretY <= vScrollOffset + (innerPadding?.top ?? 0)) {
      final targetOffset = caretY - (innerPadding?.top ?? 0);
      vscrollController.jumpTo(
        targetOffset.clamp(0, vscrollController.position.maxScrollExtent),
      );
    } else if (caretY + caretHeight > vScrollOffset + viewportHeight) {
      final targetOffset = caretY + caretHeight - viewportHeight;
      vscrollController.jumpTo(
        targetOffset.clamp(0, vscrollController.position.maxScrollExtent),
      );
    }

    final textStart = _gutterWidth + (innerPadding?.left ?? 0);
    if (caretX < textStart) {
      final targetOffset = hScrollOffset + caretX - textStart;
      hscrollController.jumpTo(
        targetOffset.clamp(0, hscrollController.position.maxScrollExtent),
      );
    } else if (caretX + 1.5 > viewportWidth) {
      final targetOffset = hScrollOffset + caretX + 1.5 - viewportWidth;
      hscrollController.jumpTo(
        targetOffset.clamp(0, hscrollController.position.maxScrollExtent),
      );
    }
    _publishCaretRect();
  }

  void _scheduleCaretSyncAfterLayout() {
    if (_caretSyncAfterLayoutScheduled || _isFoldToggleInProgress) return;
    _caretSyncAfterLayoutScheduled = true;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      _caretSyncAfterLayoutScheduled = false;
      if (!attached) return;
      if (!vscrollController.hasClients || !hscrollController.hasClients) {
        return;
      }
      _ensureCaretVisible();
    });
  }

  Future<void> _animateToLine(
    ScrollPosition position,
    double target,
    bool Function() isCurrent,
  ) {
    const duration = Duration(milliseconds: 300);
    const curve = Curves.easeInOut;
    if (controller.searchHighlights.isEmpty ||
        position is! ScrollPositionWithSingleContext ||
        (position.pixels - target).abs() <
            position.physics.toleranceFor(position).distance) {
      return position.animateTo(target, duration: duration, curve: curve);
    }
    final activity = _MatchScrollActivity(
      position,
      to: target,
      duration: duration,
      curve: curve,
      isCurrent: isCurrent,
    );
    position.beginActivity(activity);
    return activity.done;
  }

  Future<void> _scrollToLine(int line) async {
    if (line < 0 || line >= controller.lineCount) return;

    _unfoldAround(line);
    if (lineWrap) _lineExtent(line);
    final selection = controller.selection;
    final version = controller.contentVersion;
    final highlights = controller.searchHighlights;
    final followCaret =
        lineWrap && controller.getLineAtOffset(selection.extentOffset) == line;
    final position = vscrollController.position;
    var expectedOffset = position.pixels;
    bool isCurrent() =>
        attached &&
        controller.contentVersion == version &&
        controller.selection == selection &&
        identical(controller.searchHighlights, highlights) &&
        vscrollController.hasClients &&
        identical(vscrollController.position, position);

    // Painting the destination can measure more wrapped lines above it.
    // Animate once, then bound the number of layout and position corrections.
    var animated = false;
    for (var pass = 0; pass < 8; pass++) {
      if (pass > 0) {
        await WidgetsBinding.instance.endOfFrame;
        if (!isCurrent() || position.pixels != expectedOffset) return;
      }
      final top = innerPadding?.top ?? 0;
      final bottom = innerPadding?.bottom ?? 0;
      if (_foldLayoutPending ||
          (lineWrap && _lines.totalHeight + top + bottom > size.height)) {
        markNeedsLayout();
        continue;
      }
      final y = followCaret ? _getCaretInfo().offset.dy : _lineTop(line);
      final viewport = position.viewportDimension;
      final height = viewport > top + bottom
          ? viewport - top - bottom
          : viewport;
      if (animated &&
          y >= expectedOffset &&
          y + _lineHeight <= expectedOffset + height) {
        break;
      }
      final target = (y + (_lineHeight - height) / 2).clamp(
        0.0,
        position.maxScrollExtent,
      );
      if (animated) {
        if (target == expectedOffset) break;
        expectedOffset = target;
        position.jumpTo(target);
      } else {
        animated = true;
        expectedOffset = target;
        await _animateToLine(position, target, isCurrent);
        if (!isCurrent() || position.pixels != expectedOffset) return;
        if (!followCaret) break;
      }
    }
    _highlightedLine = line;
    lineHighlightController.forward(from: 0.0);
  }

  void _updateImeGeometry() {
    final conn = controller.connection;
    if (conn == null || !conn.attached) return;
    if (!vscrollController.hasClients || !hscrollController.hasClients) return;

    final caretInfo = _getCaretInfo();
    final vScroll = vscrollController.offset;
    final composing = controller.imeComposition != null;

    final caretY = caretInfo.offset.dy + (innerPadding?.top ?? 0);

    final caretInLine =
        caretInfo.offset.dx + (composing ? _imeComposingCaretDx : 0.0);
    final caretRect = Rect.fromLTWH(
      caretInLine + _textLeft,
      caretY - vScroll,
      2.0,
      caretInfo.height,
    );

    final composingRect = composing
        ? Rect.fromLTWH(
            caretInfo.offset.dx + _textLeft,
            caretY - vScroll,
            _imeComposingWidth > 0 ? _imeComposingWidth : 2.0,
            caretInfo.height,
          )
        : caretRect;

    final editableSize = size;

    if (caretRect == _lastImeCaretRect &&
        composingRect == _lastImeComposingRect &&
        editableSize == _lastImeEditableSize) {
      return;
    }
    _lastImeCaretRect = caretRect;
    _lastImeComposingRect = composingRect;
    _lastImeEditableSize = editableSize;

    conn.setEditableSizeAndTransform(editableSize, getTransformTo(null));
    conn.setCaretRect(caretRect);
    conn.setComposingRect(composingRect);
  }

  void _drawImeComposition(Canvas canvas, Offset offset, bool hasActiveFolds) {
    _imeComposingCaretDx = 0.0;
    _imeComposingWidth = 0.0;

    final comp = controller.imeComposition;
    if (comp == null || comp.displayText.isEmpty) return;

    final anchorLine = controller.getLineAtOffset(comp.anchor);
    if (anchorLine < _paintLines.first || anchorLine > _paintLines.last) return;
    if (hasActiveFolds && _isLineFolded(anchorLine)) return;

    final viewportHeight = vscrollController.position.viewportDimension;
    final viewportWidth = hscrollController.position.viewportDimension;
    final screenYBase = _screenY(offset, _lineTop(anchorLine));

    final lineStartOffset = controller.getLineStartOffset(anchorLine);
    final lineText = _lineText(anchorLine);
    final anchorCol = lineText.toUtf16Offset(comp.anchor - lineStartOffset);
    final linePara = _paragraphFor(anchorLine);

    double anchorX = 0;
    double rowTop = 0;
    final anchorBox = _boxBefore(
      anchorLine,
      lineText,
      anchorCol,
      boxHeightStyle: ui.BoxHeightStyle.max,
    );
    if (anchorBox != null) {
      anchorX = anchorBox.right;
      rowTop = _rowTopForBox(anchorBox);
    }

    final screenX = _screenX(offset, anchorX);
    final screenY = screenYBase + rowTop;
    if (screenY + _lineHeight < offset.dy ||
        screenY > offset.dy + viewportHeight) {
      return;
    }

    final baseColor =
        textStyle?.color ??
        editorTheme['root']?.color ??
        const Color(0xFFFFFFFF);
    final bgColor =
        editorTheme['root']?.backgroundColor ?? const Color(0xFF000000);
    final fontSize = textStyle?.fontSize ?? 14.0;
    final fontFamily = textStyle?.fontFamily;
    final overlayParagraphStyle = ui.ParagraphStyle(
      fontFamily: fontFamily,
      fontSize: fontSize,
      height: textStyle?.height ?? 1.2,
      textDirection: TextDirection.ltr,
      textAlign: ui.TextAlign.start,
    );
    ui.Paragraph overlayParagraph(String text, ui.TextStyle style) {
      final builder = ui.ParagraphBuilder(overlayParagraphStyle)
        ..pushStyle(style)
        ..addText(text);
      return builder.build()
        ..layout(const ui.ParagraphConstraints(width: double.infinity));
    }

    final composingPara = overlayParagraph(
      comp.displayText,
      ui.TextStyle(
        color: baseColor,
        fontSize: fontSize,
        fontFamily: fontFamily,
        fontFamilyFallback: textStyle?.fontFamilyFallback,
        decoration: TextDecoration.underline,
        decorationColor: baseColor.withAlpha(150),
      ),
    );
    final composingWidth = composingPara.longestLine;

    final remainderWidth = (linePara.longestLine - anchorX).clamp(
      0.0,
      double.infinity,
    );

    canvas.drawRect(
      Rect.fromLTWH(
        screenX,
        screenY,
        composingWidth + remainderWidth + 2,
        _lineHeight,
      ),
      Paint()..color = bgColor,
    );

    canvas.drawParagraph(composingPara, Offset(screenX, screenY));

    if (anchorCol < lineText.length) {
      final remainderEnd = SyntaxHighlighter.isPlain(lineText)
          ? linePara
                    .getClosestGlyphInfoForOffset(
                      Offset(anchorX + viewportWidth, _lineHeight / 2),
                    )
                    ?.graphemeClusterCodeUnitRange
                    .end ??
                lineText.length
          : lineText.length;
      final remainingPara = overlayParagraph(
        lineText.substring(anchorCol, max(anchorCol, remainderEnd)),
        ui.TextStyle(
          color: baseColor,
          fontSize: fontSize,
          fontFamily: fontFamily,
          fontFamilyFallback: textStyle?.fontFamilyFallback,
          fontWeight: textStyle?.fontWeight,
        ),
      );
      canvas.drawParagraph(
        remainingPara,
        Offset(screenX + composingWidth, screenY),
      );
    }

    double caretDx = 0;
    if (comp.displayCaret > 0) {
      final caretBoxes = composingPara.getBoxesForRange(
        0,
        comp.displayCaret.clamp(0, comp.displayText.length),
      );
      if (caretBoxes.isNotEmpty) caretDx = caretBoxes.last.right;
    }

    _imeComposingCaretDx = caretDx;
    _imeComposingWidth = composingWidth;

    if (focusNode.hasFocus && caretBlinkController.value > 0.5) {
      canvas.drawRect(
        Rect.fromLTWH(screenX + caretDx, screenY, 1.5, _lineHeight),
        _caretPainter,
      );
    }
  }

  void _selectWordAtOffset(int offset) {
    final line = controller.getLineAtOffset(offset);
    final lineStart = controller.getLineStartOffset(line);
    final text = _lineText(line);
    final column = text.toUtf16Offset(offset - lineStart);
    int start = column, end = column;

    while (start > 0 && isWordChar(text.codeUnitAt(start - 1))) {
      start--;
    }
    while (end < text.length && isWordChar(text.codeUnitAt(end))) {
      end++;
    }

    controller.selection = TextSelection(
      baseOffset: lineStart + text.toScalarOffset(start),
      extentOffset: lineStart + text.toScalarOffset(end),
    );
    markNeedsPaint();
  }

  void _paintMobileHandles(Canvas canvas, Offset offset) {
    final selection = controller.selection;
    final handleColor = selectionStyle.cursorBubbleColor;
    final handleRadius = _handleRadius;

    final handlePaint = Paint()
      ..color = handleColor
      ..style = PaintingStyle.fill;

    _normalHandle = null;
    if (selection.isCollapsed) {
      if (!_readOnly && (_showBubble || _selectionActive)) {
        final caretInfo = _getCaretInfo();
        final handleSize = caretInfo.height;

        final handleX = _screenX(offset, caretInfo.offset.dx);
        final handleY = _screenY(offset, caretInfo.offset.dy + _lineHeight);

        canvas.save();
        canvas.translate(handleX, handleY);
        canvas.rotate(pi / 4);
        _drawTeardrop(
          canvas,
          Rect.fromCenter(
            center: Offset((handleSize / 1.5), (handleSize / 1.5)),
            width: handleSize * 1.3,
            height: handleSize * 1.3,
          ),
          sharpCorner: _HandleCorner.topLeft,
          paint: handlePaint,
        );
        canvas.restore();

        _normalHandle = Rect.fromCenter(
          center: Offset(handleX, handleY + handleRadius),
          width: handleRadius * 2,
          height: handleRadius * 2,
        );
      }
    } else {
      if (_startHandleRect case final startRect?) {
        _drawTeardrop(
          canvas,
          startRect,
          sharpCorner: _HandleCorner.topRight,
          paint: handlePaint,
        );
      }

      if (_endHandleRect case final endRect?) {
        _drawTeardrop(
          canvas,
          endRect,
          sharpCorner: _HandleCorner.topLeft,
          paint: handlePaint,
        );
      }
    }
  }

  void _drawTeardrop(
    Canvas canvas,
    Rect rect, {
    required _HandleCorner sharpCorner,
    required Paint paint,
  }) {
    final round = Radius.circular(rect.shortestSide / 2);
    canvas.drawRSuperellipse(
      RSuperellipse.fromRectAndCorners(
        rect,
        topLeft: sharpCorner == _HandleCorner.topLeft ? Radius.zero : round,
        topRight: sharpCorner == _HandleCorner.topRight ? Radius.zero : round,
        bottomLeft: round,
        bottomRight: round,
      ),
      paint,
    );
  }

  int? get _magnifiedTextOffset {
    if (!isMobile) return null;
    final selection = controller.selection;
    if (selection.isCollapsed) {
      return _draggedHandle == _DraggedHandle.caret
          ? selection.baseOffset
          : null;
    }
    return switch (_draggedHandle) {
      _DraggedHandle.start => selection.start,
      _DraggedHandle.end => selection.end,
      _ => _selectionActive && _isDragging ? selection.extentOffset : null,
    };
  }

  // Paint runs after layout, so the caret geometry is final here, but the
  // overlay may only rebuild once the frame is done.
  void _publishMagnifier() {
    final textOffset = _magnifiedTextOffset;
    MagnifierInfo? info;
    if (textOffset != null) {
      final line = controller.getLineAtOffset(textOffset);
      final anchor = _selectionHandleAnchor(
        Offset.zero,
        line,
        textOffset - controller.getLineStartOffset(line),
      );
      final origin = localToGlobal(Offset.zero);
      info = MagnifierInfo(
        globalGesturePosition: localToGlobal(_currentPosition),
        caretRect: Rect.fromLTWH(
          anchor.dx,
          anchor.dy,
          0,
          _lineHeight,
        ).shift(origin),
        fieldBounds: origin & size,
        currentLineBoundaries: Rect.fromLTWH(
          0,
          anchor.dy,
          size.width,
          _lineHeight,
        ).shift(origin),
      );
    }
    if (magnifierNotifier.value == info) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (attached) magnifierNotifier.value = info;
    });
  }
}

enum _HandleCorner { topLeft, topRight }
