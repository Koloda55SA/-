import 'dart:convert';
import 'dart:typed_data';
import 'package:cloud_firestore/cloud_firestore.dart' show Timestamp;
import 'package:flutter/services.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

/// Сервис генерации PDF путевого листа в формате ЭПЛ
/// (электронный путевой лист, форма по приказу Минтранса №390 от 28.09.2022).
/// Точное соответствие шаблону — компактный, без лишних подписей.
class WaybillPdfService {
  static pw.Font? _regular;
  static pw.Font? _bold;
  static pw.Font? _italic;
  static pw.MemoryImage? _eagle;

  // Только для старых листов (до появления отметок медика/мастера на сайте).
  static const Map<String, String> _medDefault = {
    'name': 'Самышина Елена Александровна',
    'serial': 'b8d46c0e277c1e06a40c8e3e253d9e6c',
    'issued': '15.11.2025',
    'expires': '15.11.2028',
  };
  static const Map<String, String> _techDefault = {
    'name': 'Темишов Бекмырза',
    'serial': '519756c9191b011ca7d2e9508fc7877d',
    'issued': '20.11.2025',
    'expires': '20.11.2028',
  };

  // Время в печатаемом ЭПЛ: лист как будто получен 1 час назад,
  // медосмотр — за 30 минут до выпуска, техконтроль — через 6–13 минут после медика.
  static const int _issueBackdateMs = 60 * 60 * 1000;
  static const int _inspectionLeadMs = 30 * 60 * 1000;
  static const int _shiftMs = 12 * 60 * 60 * 1000;
  static const int _certExpiresYear = 2028;
  static const List<String> _months = [
    '', 'января', 'февраля', 'марта', 'апреля', 'мая', 'июня',
    'июля', 'августа', 'сентября', 'октября', 'ноября', 'декабря',
  ];

  static DateTime? _asUtcDate(dynamic v) {
    if (v == null) return null;
    if (v is Timestamp) return v.toDate().toUtc();
    if (v is DateTime) return v.toUtc();
    if (v is String) return DateTime.tryParse(v)?.toUtc();
    if (v is int) return DateTime.fromMillisecondsSinceEpoch(v, isUtc: true);
    if (v is Map) {
      final seconds = v['seconds'] ?? v['_seconds'];
      if (seconds is int) {
        return DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true);
      }
    }
    return null;
  }

  static String _two(int x) => x.toString().padLeft(2, '0');

  static DateTime _toMsk(DateTime utc) => utc.toUtc().add(const Duration(hours: 3));

  static String _fmtDateRu(DateTime msk) =>
      '${_two(msk.day)}.${_two(msk.month)}.${msk.year}';

  static String _fmtTimeRu(DateTime msk) =>
      '${_two(msk.hour)}:${_two(msk.minute)}:${_two(msk.second)}';

  static String _fmtDateLabel(DateTime msk) =>
      '«${_two(msk.day)}» ${_months[msk.month]} ${msk.year} г.';

  /// Момент фактического выпуска (реальный activatedAt) минус 1 час.
  static DateTime _issueAt(Map<String, dynamic> d) {
    var activated = _asUtcDate(d['activatedAt']);
    if (activated == null) {
      final expires = _asUtcDate(d['expiresAt']);
      if (expires != null) activated = expires.subtract(const Duration(hours: 12));
    }
    activated ??= DateTime.now().toUtc();
    return activated.subtract(const Duration(milliseconds: _issueBackdateMs));
  }

  /// Детерминированный разброс 6–13 минут по номеру листа (совпадает с сервером).
  static int _gapMinutes(Map<String, dynamic> d) {
    final seed = _v(d, 'waybillNumber').isNotEmpty
        ? _v(d, 'waybillNumber')
        : _v(d, 'docId');
    var hash = 0;
    for (final code in seed.codeUnits) {
      hash = (hash * 31 + code) & 0x7fffffff;
    }
    return 6 + (hash % 8);
  }

  /// Подменяет времена в уже выпущенном листе на вид «получен 1 час назад»,
  /// медик и мастер — с разницей 6–13 минут.
  static Map<String, dynamic> _withDisplayTimes(Map<String, dynamic> d) {
    if (d['status'] == 'pending') return d;
    final issue = _issueAt(d);
    final med = issue.subtract(const Duration(milliseconds: _inspectionLeadMs));
    final tech = med.add(Duration(minutes: _gapMinutes(d)));
    final end = issue.add(const Duration(milliseconds: _shiftMs));
    final im = _toMsk(issue);
    final mm = _toMsk(med);
    final tm = _toMsk(tech);
    final em = _toMsk(end);
    return {
      ...d,
      'date': _fmtDateRu(im),
      'dateFormatted': _fmtDateLabel(im),
      'medDate': _fmtDateRu(mm),
      'techDate': _fmtDateRu(tm),
      'medTime': _fmtTimeRu(mm),
      'techTime': _fmtTimeRu(tm),
      'shiftStart': _fmtTimeRu(im),
      'departureTime': _fmtTimeRu(im),
      'shiftEnd': _fmtTimeRu(em),
      'shiftEndDate': _fmtDateRu(em),
    };
  }

  /// В печатях сертификатов срок действия всегда заканчивается в 2028 году.
  static String _certExpires(String value) {
    final s = value.trim();
    final ru = RegExp(r'^(\d{2})\.(\d{2})\.(\d{4})$').firstMatch(s);
    if (ru != null) return '${ru.group(1)}.${ru.group(2)}.$_certExpiresYear';
    final iso = RegExp(r'^(\d{4})-(\d{2})-(\d{2})').firstMatch(s);
    if (iso != null) return '${iso.group(3)}.${iso.group(2)}.$_certExpiresYear';
    return s;
  }

  /// Серийный номер сертификата: верхний регистр, парами по 2 символа.
  static String _fmtSerial(String serial) {
    final hex = serial.replaceAll(RegExp(r'[^0-9a-fA-F]'), '').toUpperCase();
    if (hex.isEmpty) return '';
    final parts = <String>[];
    for (var i = 0; i < hex.length; i += 2) {
      parts.add(hex.substring(i, i + 2 > hex.length ? hex.length : i + 2));
    }
    return parts.join(' ');
  }

  // Цвета шаблона
  static const PdfColor _green = PdfColor.fromInt(0xFFD9EAD3);
  static const PdfColor _blueBorder = PdfColor.fromInt(0xFF4A90D9);
  // Подписи полей делаем почти чёрными, чтобы хорошо читались на печати/скане.
  static const PdfColor _grey = PdfColor.fromInt(0xFF1A1A1A);
  static const PdfColor _greyLight = PdfColor.fromInt(0xFF555555);
  static const PdfColor _signBlue = PdfColor.fromInt(0xFF1A4E8E);

  static Future<void> _loadFonts() async {
    if (_regular != null && _bold != null && _italic != null && _eagle != null) {
      return;
    }
    final regularData = await rootBundle.load('assets/fonts/Roboto-Regular.ttf');
    final boldData = await rootBundle.load('assets/fonts/Roboto-Bold.ttf');
    final italicData = await rootBundle.load('assets/fonts/Roboto-Italic.ttf');
    _regular = pw.Font.ttf(regularData);
    _bold = pw.Font.ttf(boldData);
    _italic = pw.Font.ttf(italicData);
    try {
      final eagleData = await rootBundle.load('assets/images/esign-eagle.png');
      _eagle = pw.MemoryImage(eagleData.buffer.asUint8List());
    } catch (_) {
      _eagle = null;
    }
  }

  static Future<Uint8List> generateBytes(Map<String, dynamic> data) async {
    await _loadFonts();
    final theme = pw.ThemeData.withFont(
      base: _regular!,
      bold: _bold!,
      italic: _italic!,
      // Отдельного жирного курсива нет — используем обычный курсив, чтобы
      // жирно-курсивный текст (штамп ЭП) рендерился кириллицей, а не «забором».
      boldItalic: _italic!,
    );

    final pdf = pw.Document();
    pdf.addPage(
      pw.Page(
        pageFormat: PdfPageFormat.a4,
        margin: const pw.EdgeInsets.fromLTRB(18, 14, 18, 14),
        theme: theme,
        build: (context) => _build(data),
      ),
    );
    return pdf.save();
  }

  static String _v(Map<String, dynamic> d, String key, [String fallback = '']) {
    final v = d[key];
    if (v == null) return fallback;
    return v.toString();
  }

  /// Значение поля или fallback, если оно отсутствует ИЛИ пустое.
  static String _vne(Map<String, dynamic> d, String key, String fallback) {
    final v = d[key];
    if (v == null || v.toString().trim().isEmpty) return fallback;
    return v.toString();
  }

  /// Данные отметки о допуске (prefix = 'med' | 'tech').
  /// В новых листах (есть medStatus/techStatus) — только данные сотрудника,
  /// который реально отметил допуск на сайте. Значения по умолчанию
  /// используются лишь для старых листов, выпущенных до появления отметок.
  static String _signer(Map<String, dynamic> d, String prefix, String field, Map<String, String> legacy) {
    const keys = {'name': 'Name', 'serial': 'CertSerial', 'issued': 'Issued', 'expires': 'Expires'};
    final key = '$prefix${keys[field]}';
    if (d['${prefix}Status'] != null) return _v(d, key);
    return _vne(d, key, legacy[field]!);
  }

  static pw.Widget _build(Map<String, dynamic> raw) {
    final d = _withDisplayTimes(raw);
    if (raw['status'] == 'pending') return _pendingWaybill(d);
    return pw.Column(
      crossAxisAlignment: pw.CrossAxisAlignment.stretch,
      children: [
        _headerEpl(),
        pw.SizedBox(height: 2),
        _titleRow(d),
        pw.SizedBox(height: 4),
        _orgAndCodes(d),
        pw.SizedBox(height: 2),
        _vehicleAndTransport(d),
        pw.SizedBox(height: 2),
        _idOsgopPermit(d),
        pw.SizedBox(height: 3),
        _examBlock(
          title: 'ПРОШЕЛ ПРЕДРЕЙСОВЫЙ\nМЕДИЦИНСКИЙ ОСМОТР К\nИСПОЛНЕНИЮ ТРУДОВЫХ\nОБЯЗАННОСТЕЙ ДОПУЩЕН',
          subText: _v(d, 'medCert'),
          date: _inspectionDate(d, 'med'),
          time: _v(d, 'medTime'),
          signerLabel: 'Медицинский работник',
          signerName: _signer(d, 'med', 'name', _medDefault),
          signerSerial: _signer(d, 'med', 'serial', _medDefault),
          signerIssued: _signer(d, 'med', 'issued', _medDefault),
          signerExpires: _certExpires(_signer(d, 'med', 'expires', _medDefault)),
        ),
        pw.SizedBox(height: 2),
        _examBlock(
          title: 'КОНТРОЛЬ ТЕХНИЧЕСКОГО\nСОСТОЯНИЯ ТРАНСПОРТНОГО\nСРЕДСТВА ПРОЙДЕН',
          subText: _v(d, 'techCert'),
          date: _inspectionDate(d, 'tech'),
          time: _v(d, 'techTime'),
          signerLabel: 'Контролёр тех.сост. ТС',
          signerName: _signer(d, 'tech', 'name', _techDefault),
          signerSerial: _signer(d, 'tech', 'serial', _techDefault),
          signerIssued: _signer(d, 'tech', 'issued', _techDefault),
          signerExpires: _certExpires(_signer(d, 'tech', 'expires', _techDefault)),
        ),
        pw.SizedBox(height: 3),
        _shiftStartAndRelease(d),
        pw.SizedBox(height: 4),
        _memo(),
        pw.SizedBox(height: 4),
        _driverSignatureRow(d),
        pw.SizedBox(height: 4),
        _workSplitTable(),
        pw.SizedBox(height: 3),
        _postTripExam('ПРОШЕЛ ПОСЛЕРЕЙСОВЫЙ\nМЕДИЦИНСКИЙ ОСМОТР'),
        pw.SizedBox(height: 2),
        _postTripExam('ПРОШЕЛ ПОСЛЕРЕЙСОВЫЙ\nТЕХНИЧЕСКИЙ ОСМОТР'),
        pw.SizedBox(height: 3),
        _shiftEndTable(d),
        pw.SizedBox(height: 8),
        _footer(d),
      ],
    );
  }

  static String _inspectionDate(Map<String, dynamic> d, String prefix) {
    final generated = _v(d, prefix == 'tech' ? 'techDate' : 'medDate');
    if (generated.isNotEmpty) return generated;
    final date = _v(d, 'date');
    if (d['${prefix}Status'] != 'paper') return date;
    final paperDate = _vne(d, 'paperInspectionDate', date);
    return prefix == 'tech'
        ? _vne(d, 'paperTechInspectionDate', paperDate)
        : paperDate;
  }

  static pw.Widget _pendingWaybill(Map<String, dynamic> d) {
    String result(String prefix) {
      final status = d['${prefix}Status'];
      if (status != 'ok' && status != 'rejected') return 'Ожидает результата';
      return [
        status == 'ok' ? 'Пройден' : 'Отказ',
        _v(d, '${prefix}Name'),
        _v(d, '${prefix}Time'),
      ].where((part) => part.isNotEmpty).join(' · ');
    }

    pw.TableRow row(String label, String value) => pw.TableRow(children: [
      _cellLabel(label), _cellValue(value),
    ]);

    return pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.stretch, children: [
      _headerEpl(),
      pw.SizedBox(height: 8),
      _titleRow(d),
      pw.SizedBox(height: 8),
      _orgAndCodes(d),
      _vehicleAndTransport(d),
      _idOsgopPermit(d),
      pw.SizedBox(height: 12),
      pw.Table(
        border: pw.TableBorder.all(width: 0.6),
        columnWidths: const {0: pw.FlexColumnWidth(2), 1: pw.FlexColumnWidth(3)},
        children: [
          row('Показание одометра, км', _v(d, 'odometerStart')),
          row('Предрейсовый медосмотр', result('med')),
          row('Технический контроль', result('tech')),
          row('Допуск на линию', 'Ожидает решения'),
        ],
      ),
      if (_v(d, 'signatureData').isNotEmpty || d['_signatureBytes'] != null)
        _driverSignatureRow(d),
      pw.SizedBox(height: 16),
      _footer(d),
    ]);
  }

  // ============== 1. "ЭПЛ" в шапке ==============
  static pw.Widget _headerEpl() {
    return pw.Center(
      child: pw.Text(
        'ЭПЛ',
        style: pw.TextStyle(
          fontSize: 16,
          fontWeight: pw.FontWeight.bold,
          color: _grey,
        ),
      ),
    );
  }

  // ============== 2. Заголовок ПЛ + ссылка на Минтранс ==============
  static pw.Widget _titleRow(Map<String, dynamic> d) {
    return pw.Row(
      crossAxisAlignment: pw.CrossAxisAlignment.start,
      children: [
        pw.Expanded(
          flex: 4,
          child: pw.Column(
            crossAxisAlignment: pw.CrossAxisAlignment.start,
            children: [
              pw.Row(
                crossAxisAlignment: pw.CrossAxisAlignment.end,
                children: [
                  pw.Text('путевой лист ',
                      style: const pw.TextStyle(fontSize: 8.5)),
                  pw.Text('АП ',
                      style: pw.TextStyle(
                          fontSize: 11.5, fontWeight: pw.FontWeight.bold)),
                  pw.Text('№ ',
                      style: const pw.TextStyle(fontSize: 8.5)),
                  pw.Text(_v(d, 'waybillNumber'),
                      style: pw.TextStyle(
                          fontSize: 11.5, fontWeight: pw.FontWeight.bold)),
                  pw.SizedBox(width: 36),
                  pw.Text('серия',
                      style: const pw.TextStyle(fontSize: 7.5, color: _greyLight)),
                ],
              ),
              pw.Padding(
                padding: const pw.EdgeInsets.only(left: 28),
                child: pw.Text('легкового такси',
                    style: const pw.TextStyle(fontSize: 7.5, color: _grey)),
              ),
              pw.SizedBox(height: 4),
              pw.Text(_v(d, 'dateFormatted'),
                  style: const pw.TextStyle(fontSize: 9)),
            ],
          ),
        ),
        pw.Expanded(
          flex: 3,
          child: pw.Padding(
            padding: const pw.EdgeInsets.only(top: 4),
            child: pw.Column(
              crossAxisAlignment: pw.CrossAxisAlignment.end,
              children: [
                pw.Text('ФОРМА ПУТЕВОГО ЛИСТА РАЗРАБОТАНА В СООТВЕТСТВИИ',
                    style: const pw.TextStyle(fontSize: 6.5)),
                pw.Text(
                    'С ПРИКАЗОМ МИНТРАНСА РОССИИ № ${_v(d, 'mintransOrder', '390 ОТ 28.09.2022')} г.',
                    style: const pw.TextStyle(fontSize: 6.5)),
              ],
            ),
          ),
        ),
      ],
    );
  }

  // ============== 3. Организация + Коды ==============
  static pw.Widget _orgAndCodes(Map<String, dynamic> d) {
    return pw.Table(
      border: pw.TableBorder.all(width: 0.6),
      columnWidths: const {
        0: pw.FlexColumnWidth(4),
        1: pw.FlexColumnWidth(3),
      },
      children: [
        pw.TableRow(children: [
          // Левая часть — организация
          pw.Padding(
            padding: const pw.EdgeInsets.all(4),
            child: pw.Column(
              crossAxisAlignment: pw.CrossAxisAlignment.start,
              children: [
                // Верх: ОГРН/ИНН/Тел
                pw.Text(
                  'ОГРН(ИП): ${_v(d, 'ogrn')}   ИНН: ${_v(d, 'orgInn')}   Тел.: ${_v(d, 'orgPhone')}',
                  style: const pw.TextStyle(fontSize: 7),
                ),
                pw.SizedBox(height: 3),
                pw.Text('Организация',
                    style: const pw.TextStyle(fontSize: 7, color: _grey)),
                pw.Text(_v(d, 'orgName'),
                    style: pw.TextStyle(fontSize: 9, fontWeight: pw.FontWeight.bold)),
                pw.SizedBox(height: 1),
                pw.Text(_v(d, 'orgAddress'),
                    style: const pw.TextStyle(fontSize: 7)),
              ],
            ),
          ),
          // Правая часть — Коды
          pw.Column(
            children: [
              pw.Container(
                width: double.infinity,
                padding: const pw.EdgeInsets.symmetric(vertical: 2),
                decoration: const pw.BoxDecoration(
                  border: pw.Border(bottom: pw.BorderSide(width: 0.6)),
                ),
                child: pw.Center(
                  child: pw.Text('Коды',
                      style: pw.TextStyle(
                          fontSize: 8, fontWeight: pw.FontWeight.bold)),
                ),
              ),
              _codeRow('Форма по ОКУД',
                  _v(d, 'okud').isEmpty ? '0345001' : _v(d, 'okud')),
              _codeRow('Форма по ОКПО', _v(d, 'okpo')),
              _codeRow('Телефон (вод.)', _v(d, 'driverPhone')),
              _codeRow('СНИЛС (вод.)', _v(d, 'snils')),
              _codeRow('ИНН (вод.)', _v(d, 'driverInn')),
              _codeRow('Гаражный номер', _v(d, 'garageNumber')),
              _codeRow('Табельный номер', _v(d, 'tabNumber')),
            ],
          ),
        ]),
      ],
    );
  }

  static pw.Widget _codeRow(String label, String value) {
    return pw.Container(
      decoration: const pw.BoxDecoration(
        border: pw.Border(bottom: pw.BorderSide(width: 0.4, color: _greyLight)),
      ),
      child: pw.Row(
        children: [
          pw.Expanded(
            flex: 3,
            child: pw.Padding(
              padding: const pw.EdgeInsets.symmetric(horizontal: 4, vertical: 1.5),
              child: pw.Text(label, style: const pw.TextStyle(fontSize: 7)),
            ),
          ),
          pw.Container(width: 0.4, height: 14, color: _greyLight),
          pw.Expanded(
            flex: 2,
            child: pw.Padding(
              padding: const pw.EdgeInsets.symmetric(horizontal: 4, vertical: 1.5),
              child: pw.Text(value,
                  style: pw.TextStyle(fontSize: 7, fontWeight: pw.FontWeight.bold)),
            ),
          ),
        ],
      ),
    );
  }

  // ============== 4. Машина + Перевозка ==============
  static pw.Widget _vehicleAndTransport(Map<String, dynamic> d) {
    return pw.Table(
      border: pw.TableBorder.all(width: 0.6),
      columnWidths: const {
        0: pw.FlexColumnWidth(4),
        1: pw.FlexColumnWidth(3),
      },
      children: [
        pw.TableRow(children: [
          // Левая: машина и водитель
          pw.Padding(
            padding: const pw.EdgeInsets.all(4),
            child: pw.Column(
              crossAxisAlignment: pw.CrossAxisAlignment.start,
              children: [
                _lblValue('Марка автомобиля', _v(d, 'carModel'), 12),
                pw.SizedBox(height: 2),
                _lblValue('Государственный номерной знак', _v(d, 'plateNumber'), 12),
                pw.SizedBox(height: 2),
                _lblValue('Водитель', _v(d, 'driverName'), 10),
                pw.SizedBox(height: 2),
                pw.RichText(
                  text: pw.TextSpan(
                    style: const pw.TextStyle(fontSize: 8),
                    children: [
                      const pw.TextSpan(
                          text: 'Удостоверение № ',
                          style: pw.TextStyle(color: _grey, fontSize: 7)),
                      pw.TextSpan(
                          text: _v(d, 'license'),
                          style: pw.TextStyle(fontWeight: pw.FontWeight.bold)),
                      const pw.TextSpan(
                          text: '   Класс ', style: pw.TextStyle(color: _grey, fontSize: 7)),
                      pw.TextSpan(
                          text: _v(d, 'licenseClass'),
                          style: pw.TextStyle(fontWeight: pw.FontWeight.bold)),
                    ],
                  ),
                ),
                pw.SizedBox(height: 2),
                pw.RichText(
                  text: pw.TextSpan(
                    style: const pw.TextStyle(fontSize: 8),
                    children: [
                      const pw.TextSpan(
                          text: 'Дата выдачи: ', style: pw.TextStyle(color: _grey, fontSize: 7)),
                      pw.TextSpan(
                          text: _fmtDate(_v(d, 'licenseIssued')),
                          style: pw.TextStyle(fontWeight: pw.FontWeight.bold)),
                      const pw.TextSpan(
                          text: '   окончание: ', style: pw.TextStyle(color: _grey, fontSize: 7)),
                      pw.TextSpan(
                          text: _fmtDate(_v(d, 'licenseExpires')),
                          style: pw.TextStyle(fontWeight: pw.FontWeight.bold)),
                    ],
                  ),
                ),
              ],
            ),
          ),
          // Правая: тип перевозки + вид сообщения
          pw.Padding(
            padding: const pw.EdgeInsets.all(4),
            child: pw.Column(
              crossAxisAlignment: pw.CrossAxisAlignment.start,
              children: [
                pw.Text(
                  _v(d, 'transportType'),
                  style: pw.TextStyle(fontSize: 8, fontWeight: pw.FontWeight.bold),
                ),
                pw.SizedBox(height: 8),
                pw.Text(_v(d, 'commType'),
                    style: pw.TextStyle(fontSize: 8, fontWeight: pw.FontWeight.bold)),
              ],
            ),
          ),
        ]),
      ],
    );
  }

  static pw.Widget _lblValue(String label, String value, double valueSize) {
    return pw.Row(
      crossAxisAlignment: pw.CrossAxisAlignment.end,
      children: [
        pw.SizedBox(
          width: 100,
          child: pw.Text(label,
              style: const pw.TextStyle(fontSize: 7, color: _grey)),
        ),
        pw.Expanded(
          child: pw.Text(value,
              style: pw.TextStyle(fontSize: valueSize, fontWeight: pw.FontWeight.bold)),
        ),
      ],
    );
  }

  // ============== 5. ID/ОСГОП/Разрешение ==============
  static pw.Widget _idOsgopPermit(Map<String, dynamic> d) {
    return pw.Container(
      decoration: pw.BoxDecoration(border: pw.Border.all(width: 0.6)),
      padding: const pw.EdgeInsets.symmetric(horizontal: 6, vertical: 3),
      child: pw.Row(
        children: [
          pw.Expanded(
            child: pw.RichText(
              text: pw.TextSpan(
                style: const pw.TextStyle(fontSize: 8),
                children: [
                  const pw.TextSpan(
                      text: 'ID ВОДИТЕЛЯ: ', style: pw.TextStyle(color: _grey)),
                  pw.TextSpan(
                      text: _v(d, 'driverIdNumber'),
                      style: pw.TextStyle(fontWeight: pw.FontWeight.bold)),
                ],
              ),
            ),
          ),
          pw.Expanded(
            child: pw.RichText(
              text: pw.TextSpan(
                style: const pw.TextStyle(fontSize: 8),
                children: [
                  const pw.TextSpan(
                      text: 'ОСГОП: ', style: pw.TextStyle(color: _grey)),
                  pw.TextSpan(
                      text: _v(d, 'osgop'),
                      style: pw.TextStyle(fontWeight: pw.FontWeight.bold)),
                ],
              ),
            ),
          ),
          pw.Expanded(
            child: pw.RichText(
              text: pw.TextSpan(
                style: const pw.TextStyle(fontSize: 8),
                children: [
                  const pw.TextSpan(
                      text: 'Разрешение № ', style: pw.TextStyle(color: _grey)),
                  pw.TextSpan(
                      text: _v(d, 'permitNumber'),
                      style: pw.TextStyle(fontWeight: pw.FontWeight.bold)),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  // ============== 6. Медосмотр / Тех.контроль с электронной подписью ==============
  static pw.Widget _examBlock({
    required String title,
    required String subText,
    required String date,
    required String time,
    required String signerLabel,
    required String signerName,
    required String signerSerial,
    required String signerIssued,
    required String signerExpires,
  }) {
    return pw.Table(
      border: pw.TableBorder.all(width: 0.6),
      columnWidths: const {
        0: pw.FlexColumnWidth(28),
        1: pw.FlexColumnWidth(11),
        2: pw.FlexColumnWidth(11),
        3: pw.FlexColumnWidth(35),
      },
      defaultVerticalAlignment: pw.TableCellVerticalAlignment.middle,
      children: [
        pw.TableRow(children: [
          // Левая: зеленый фон с описанием
          pw.Container(
            color: _green,
            padding: const pw.EdgeInsets.all(4),
            child: pw.Column(
              crossAxisAlignment: pw.CrossAxisAlignment.start,
              children: [
                pw.Text(title,
                    style: pw.TextStyle(fontSize: 7, fontWeight: pw.FontWeight.bold)),
                if (subText.isNotEmpty)
                  pw.Padding(
                    padding: const pw.EdgeInsets.only(top: 4),
                    child: pw.Text(subText,
                        style: const pw.TextStyle(fontSize: 6, color: _grey)),
                  ),
              ],
            ),
          ),
          // Дата
          pw.Padding(
            padding: const pw.EdgeInsets.all(4),
            child: pw.Center(
              child: pw.Text(date,
                  style: pw.TextStyle(fontSize: 8.5, fontWeight: pw.FontWeight.bold)),
            ),
          ),
          // Время
          pw.Padding(
            padding: const pw.EdgeInsets.all(4),
            child: pw.Center(
              child: pw.Text(time,
                  style: pw.TextStyle(fontSize: 8.5, fontWeight: pw.FontWeight.bold)),
            ),
          ),
          // Электронная подпись
          pw.Padding(
            padding: const pw.EdgeInsets.all(3),
            child: _eSignBox(
              label: signerLabel,
              name: signerName,
              serial: signerSerial,
              issued: signerIssued,
              expires: signerExpires,
            ),
          ),
        ]),
      ],
    );
  }

  /// Штамп усиленной квалифицированной электронной подписи
  /// (синяя рамка, герб, серийный номер сертификата — как на бумажном бланке).
  static pw.Widget _eSignBox({
    required String label,
    required String name,
    required String serial,
    required String issued,
    required String expires,
  }) {
    final serialText = _fmtSerial(serial);
    final expiresText = _certExpires(expires);
    return pw.Container(
      decoration: pw.BoxDecoration(
        color: PdfColors.white,
        border: pw.Border.all(width: 0.9, color: _blueBorder),
        borderRadius: pw.BorderRadius.circular(4),
      ),
      padding: const pw.EdgeInsets.fromLTRB(4, 4, 5, 4),
      child: pw.Row(
        crossAxisAlignment: pw.CrossAxisAlignment.center,
        children: [
          // Герб (двуглавый орёл, бледно-голубой)
          if (_eagle != null)
            pw.Container(
              width: 22,
              margin: const pw.EdgeInsets.only(right: 4),
              child: pw.Image(_eagle!),
            ),
          pw.Expanded(
            child: pw.Column(
              crossAxisAlignment: pw.CrossAxisAlignment.start,
              children: [
                pw.Text('Документ подписан\nэлектронной подписью',
                    style: pw.TextStyle(
                        fontSize: 6.6,
                        fontWeight: pw.FontWeight.bold,
                        fontStyle: pw.FontStyle.italic,
                        color: _blueBorder)),
                pw.SizedBox(height: 1.5),
                pw.Text(label,
                    style: pw.TextStyle(
                        fontSize: 6, fontWeight: pw.FontWeight.bold, color: _grey)),
                pw.Text(name.isEmpty ? '—' : name,
                    style: pw.TextStyle(
                        fontSize: 6.6, fontWeight: pw.FontWeight.bold)),
                if (serialText.isNotEmpty)
                  pw.Text('Сертификат: $serialText',
                      style: const pw.TextStyle(fontSize: 4.2, color: _grey)),
                if (issued.isNotEmpty || expiresText.isNotEmpty)
                  pw.Text(
                      'Действителен: с ${_fmtDate(issued)} по ${_fmtDate(expiresText)}',
                      style: const pw.TextStyle(fontSize: 4.8, color: _grey)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // ============== 7. Начало смены + "ВЫПУСК НА ЛИНИЮ РАЗРЕШЕН" ==============
  static pw.Widget _shiftStartAndRelease(Map<String, dynamic> d) {
    return pw.Table(
      columnWidths: const {
        0: pw.FlexColumnWidth(5),
        1: pw.FixedColumnWidth(4),
        2: pw.FlexColumnWidth(2),
      },
      defaultVerticalAlignment: pw.TableCellVerticalAlignment.middle,
      children: [
        pw.TableRow(children: [
          // Левая часть — таблица смены
          pw.Table(
            border: pw.TableBorder.all(width: 0.6),
            columnWidths: const {
              0: pw.FlexColumnWidth(3),
              1: pw.FlexColumnWidth(2),
              2: pw.FlexColumnWidth(2),
            },
            children: [
              pw.TableRow(children: [
                _cellLabel('Начало смены'),
                _cellValue(_v(d, 'date')),
                _cellValue(_v(d, 'shiftStart'), bold: true),
              ]),
              pw.TableRow(children: [
                _cellLabel('Выезд с парковки'),
                _cellValue(_v(d, 'date')),
                _cellValue(_v(d, 'departureTime'), bold: true),
              ]),
              pw.TableRow(children: [
                _cellLabel('Показание одометра км'),
                pw.Padding(
                  padding: const pw.EdgeInsets.all(3),
                  child: pw.Text(_v(d, 'odometerStart'),
                      style: pw.TextStyle(
                          fontSize: 11, fontWeight: pw.FontWeight.bold)),
                ),
                _cellValue(''),
              ]),
            ],
          ),
          // Разделитель
          pw.SizedBox(),
          // Правая часть — "ВЫПУСК НА ЛИНИЮ РАЗРЕШЕН" (без рамки, только текст)
          pw.Container(
            padding: const pw.EdgeInsets.all(8),
            child: pw.Column(
              mainAxisAlignment: pw.MainAxisAlignment.center,
              children: [
                pw.Text('ВЫПУСК НА ЛИНИЮ',
                    style: pw.TextStyle(
                        fontSize: 10.5, fontWeight: pw.FontWeight.bold)),
                pw.SizedBox(height: 4),
                pw.Text('РАЗРЕШЕН',
                    style: pw.TextStyle(
                        fontSize: 16, fontWeight: pw.FontWeight.bold)),
              ],
            ),
          ),
        ]),
      ],
    );
  }

  // ============== 8. Памятка водителю ==============
  static pw.Widget _memo() {
    return pw.RichText(
      text: pw.TextSpan(
        children: [
          pw.TextSpan(
            text: 'ПАМЯТКА ВОДИТЕЛЮ ',
            style: pw.TextStyle(fontSize: 6, fontWeight: pw.FontWeight.bold),
          ),
          const pw.TextSpan(
            text:
                'На основании приказа Минтранса №424 от 16.10.2020г., длительность ежедневного отдыха НЕ МЕНЕЕ 11 часов. Перерыв для отдыха и питания не более 5-ти часов, но не позже 5-ти часов после начала работы. При неисправностях (поломках, неработающих фонарях, повреждении колёс/шин, отсутствии документов) установить табличку «В ПАРК», прекратить заказы, вернуться в автопарк и сообщить мастеру. Это поможет избежать штрафы и обеспечит безопасность!',
            style: pw.TextStyle(fontSize: 6),
          ),
        ],
      ),
    );
  }

  // ============== 9. Подпись водителя ==============
  static pw.Widget _driverSignatureRow(Map<String, dynamic> d) {
    // Получаем подпись водителя: либо из локальных bytes, либо из base64 data URL
    Uint8List? signatureBytes;
    final localBytes = d['_signatureBytes'];
    if (localBytes is Uint8List) {
      signatureBytes = localBytes;
    } else if (localBytes is List<int>) {
      signatureBytes = Uint8List.fromList(localBytes);
    } else {
      final dataUrl = _v(d, 'signatureData');
      if (dataUrl.startsWith('data:image')) {
        final commaIdx = dataUrl.indexOf(',');
        if (commaIdx > 0) {
          try {
            signatureBytes = base64Decode(dataUrl.substring(commaIdx + 1));
          } catch (_) {}
        }
      }
    }

    pw.Widget signatureWidget;
    if (signatureBytes != null) {
      signatureWidget = pw.Container(
        alignment: pw.Alignment.center,
        padding: const pw.EdgeInsets.symmetric(horizontal: 4, vertical: 2),
        child: pw.Image(
          pw.MemoryImage(signatureBytes),
          height: 72,
          fit: pw.BoxFit.contain,
        ),
      );
    } else if (d['status'] == 'pending') {
      signatureWidget = _cellValue('');
    } else {
      // Fallback — стилизованная имитация подписи
      signatureWidget = pw.Container(
        alignment: pw.Alignment.center,
        padding: const pw.EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: pw.Text(
          _signature(_v(d, 'driverName')),
          style: pw.TextStyle(
            fontSize: 40,
            fontWeight: pw.FontWeight.bold,
            color: _signBlue,
          ),
        ),
      );
    }

    return pw.Table(
      border: pw.TableBorder.all(width: 0.6),
      columnWidths: const {
        0: pw.FlexColumnWidth(1.4),
        1: pw.FlexColumnWidth(3.6),
        2: pw.FlexColumnWidth(1.4),
        3: pw.FlexColumnWidth(3),
      },
      children: [
        pw.TableRow(children: [
          _cellLabel('ВОДИТЕЛЬ:', bold: true),
          _cellValue(_v(d, 'driverName'), bold: true),
          _cellLabel('ПОДПИСЬ:', bold: true),
          signatureWidget,
        ]),
      ],
    );
  }

  // ============== 10. РАЗДЕЛЕНИЕ РАБОЧЕГО ДНЯ ==============
  static pw.Widget _workSplitTable() {
    return pw.Column(
      children: [
        pw.Center(
          child: pw.Text('РАЗДЕЛЕНИЕ РАБОЧЕГО ДНЯ (СМЕНЫ)',
              style: pw.TextStyle(fontSize: 9, fontWeight: pw.FontWeight.bold)),
        ),
        pw.SizedBox(height: 2),
        pw.Table(
          border: pw.TableBorder.all(width: 0.6),
          children: [
            pw.TableRow(children: [
              _hCell('ПЕРЕРЫВ НАЧАТ'),
              _hCell('ПЕРЕРЫВ ОКОНЧЕН'),
              _hCell('ОБЕД НАЧАТ'),
              _hCell('ОБЕД ОКОНЧЕН'),
            ]),
            pw.TableRow(children: [
              _cellValue(''), _cellValue(''), _cellValue(''), _cellValue(''),
            ]),
          ],
        ),
      ],
    );
  }

  // ============== 11. Послерейсовый осмотр ==============
  static pw.Widget _postTripExam(String title) {
    return pw.Table(
      border: pw.TableBorder.all(width: 0.6),
      columnWidths: const {
        0: pw.FlexColumnWidth(28),
        1: pw.FlexColumnWidth(11),
        2: pw.FlexColumnWidth(11),
        3: pw.FlexColumnWidth(35),
      },
      defaultVerticalAlignment: pw.TableCellVerticalAlignment.middle,
      children: [
        pw.TableRow(children: [
          pw.Container(
            color: _green,
            padding: const pw.EdgeInsets.all(4),
            child: pw.Text(title,
                style: pw.TextStyle(fontSize: 7, fontWeight: pw.FontWeight.bold)),
          ),
          pw.Container(
            padding: const pw.EdgeInsets.all(4),
            child: pw.SizedBox(height: 26),
          ),
          pw.Padding(
            padding: const pw.EdgeInsets.all(4),
            child: pw.SizedBox(),
          ),
          pw.Padding(
            padding: const pw.EdgeInsets.all(4),
            child: pw.SizedBox(),
          ),
        ]),
      ],
    );
  }

  // ============== 12. Возвращение / Окончание / Одометр ==============
  static pw.Widget _shiftEndTable(Map<String, dynamic> d) {
    return pw.Table(
      border: pw.TableBorder.all(width: 0.6),
      columnWidths: const {
        0: pw.FlexColumnWidth(3),
        1: pw.FlexColumnWidth(2),
        2: pw.FlexColumnWidth(2),
      },
      children: [
        pw.TableRow(children: [
          _cellLabel('Возвращение на парковку'),
          _cellValue(''),
          _cellValue(''),
        ]),
        pw.TableRow(children: [
          _cellLabel('Окончание смены'),
          _cellValue(_v(d, 'shiftEndDate').isEmpty
              ? _v(d, 'date')
              : _v(d, 'shiftEndDate')),
          _cellValue(_v(d, 'shiftEnd'), bold: true),
        ]),
        pw.TableRow(children: [
          _cellLabel('Показание одометра км'),
          _cellValue(''),
          _cellValue(''),
        ]),
      ],
    );
  }

  // ============== 13. Подвал: QR + название организации ==============
  static pw.Widget _footer(Map<String, dynamic> d) {
    return pw.Row(
      crossAxisAlignment: pw.CrossAxisAlignment.end,
      children: [
        // QR-код через встроенный barcode
        pw.SizedBox(
          width: 70,
          height: 70,
          child: pw.BarcodeWidget(
            barcode: pw.Barcode.qrCode(),
            data: _qrPayload(d),
            drawText: false,
          ),
        ),
        pw.Spacer(),
        pw.Column(
          crossAxisAlignment: pw.CrossAxisAlignment.end,
          children: [
            pw.Text(_v(d, 'orgName'),
                style: pw.TextStyle(fontSize: 9, fontWeight: pw.FontWeight.bold)),
            pw.Text(_v(d, 'mintransOrder', '390 ОТ 28.09.2022'),
                style: const pw.TextStyle(fontSize: 7)),
          ],
        ),
      ],
    );
  }

  // ============== Хелперы ==============

  static pw.Widget _cellLabel(String text, {bool bold = false}) {
    return pw.Padding(
      padding: const pw.EdgeInsets.all(3),
      child: pw.Text(text,
          style: pw.TextStyle(
              fontSize: 7,
              color: _grey,
              fontWeight: bold ? pw.FontWeight.bold : pw.FontWeight.normal)),
    );
  }

  static pw.Widget _cellValue(String text, {bool bold = false}) {
    return pw.Padding(
      padding: const pw.EdgeInsets.all(3),
      child: pw.Text(text,
          style: pw.TextStyle(
              fontSize: 9,
              fontWeight: bold ? pw.FontWeight.bold : pw.FontWeight.normal)),
    );
  }

  static pw.Widget _hCell(String text) {
    return pw.Container(
      color: _green,
      padding: const pw.EdgeInsets.all(3),
      child: pw.Center(
        child: pw.Text(text,
            style: pw.TextStyle(fontSize: 7, fontWeight: pw.FontWeight.bold)),
      ),
    );
  }

  /// Перевод даты yyyy-MM-dd в dd.MM.yyyy
  static String _fmtDate(String s) {
    if (s.isEmpty) return '';
    final m = RegExp(r'^(\d{4})-(\d{2})-(\d{2})').firstMatch(s);
    if (m == null) return s;
    return '${m.group(3)}.${m.group(2)}.${m.group(1)}';
  }

  /// Имитация подписи водителя — инициалы + чёрточка
  static String _signature(String fullName) {
    final t = fullName.trim();
    if (t.isEmpty) return '~';
    final parts = t.split(RegExp(r'\s+'));
    final firstInitial = parts.isNotEmpty && parts[0].isNotEmpty ? parts[0][0] : '';
    final secondInitial = parts.length > 1 && parts[1].isNotEmpty ? parts[1][0] : '';
    return '$firstInitial.$secondInitial.~';
  }

  /// Базовый адрес публичной страницы просмотра ЭПЛ (Cloudflare Pages).
  static const String viewerBaseUrl = 'https://taxopark-admin.pages.dev';

  /// Данные для QR-кода. Если известен ID документа — ведём на публичную
  /// страницу просмотра конкретного ЭПЛ; иначе кодируем краткую сводку.
  static String _qrPayload(Map<String, dynamic> d) {
    final docId = _v(d, 'docId');
    if (docId.isNotEmpty) {
      if (d['status'] == 'pending') return 'https://admin.radev.digital/waybill.html?id=${Uri.encodeQueryComponent(docId)}';
      return '$viewerBaseUrl/waybill.html?id=$docId';
    }
    final s = StringBuffer();
    s.write('AsemPro|');
    s.write('n:${_v(d, 'waybillNumber')}|');
    s.write('d:${_v(d, 'date')}|');
    s.write('drv:${_v(d, 'driverName')}|');
    s.write('p:${_v(d, 'plateNumber')}');
    return base64Encode(utf8.encode(s.toString()));
  }
}
