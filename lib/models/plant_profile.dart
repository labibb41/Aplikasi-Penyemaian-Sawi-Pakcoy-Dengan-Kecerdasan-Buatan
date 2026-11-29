class PlantProfile {
  final int id;
  final String name;
  final double suhuMin;
  final double suhuMax;
  final int durasiSiram;
  final bool autoAktif;
  final List<String> jamSiram;
  final int masaGelap;
  final int masaTerang;
  final DateTime tglMulai;
  final int hariKe;
  final String faseAwal;
  final String jamMulai;
  final String jamSelesai;
  final String jamMulaiH1;
  final String jumlahLampu;

  PlantProfile({
    required this.id,
    required this.name,
    required this.suhuMin,
    required this.suhuMax,
    required this.durasiSiram,
    required this.autoAktif,
    required this.jamSiram,
    required this.masaGelap,
    required this.masaTerang,
    required this.tglMulai,
    this.hariKe = 1,
    required this.faseAwal,
    required this.jamMulai,
    required this.jamSelesai,
    required this.jamMulaiH1,
    required this.jumlahLampu,
  });

  int get totalHari => masaGelap + masaTerang;
  DateTime get tglSelesai => tglMulai.add(Duration(days: totalHari));

  Map<String, dynamic> toMap() => {
        'id': id,
        'name': name,
        'suhuMin': suhuMin,
        'suhuMax': suhuMax,
        'durasiSiram': durasiSiram,
        'autoAktif': autoAktif,
        'jamSiram': jamSiram,
        'masaGelap': masaGelap,
        'masaTerang': masaTerang,
        'tglMulai': tglMulai.toIso8601String(),
        'faseAwal': faseAwal,
        'jamMulai': jamMulai,
        'jamSelesai': jamSelesai,
        'jamMulaiH1': jamMulaiH1,
        'jumlahLampu': jumlahLampu,
      };

  factory PlantProfile.fromMap(Map<String, dynamic> map) {
    final rawDate = map['tglMulai'];
    final DateTime start;
    if (rawDate is DateTime) {
      start = rawDate;
    } else if (rawDate != null && rawDate.runtimeType.toString() == 'Timestamp') {
      start = (rawDate as dynamic).toDate() as DateTime;
    } else {
      start = DateTime.tryParse(rawDate?.toString() ?? '') ?? DateTime.now();
    }

    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final startDay = DateTime(start.year, start.month, start.day);
    final hariKe = (today.difference(startDay).inDays + 1).clamp(1, 999);

    return PlantProfile(
      id: (map['id'] as num?)?.toInt() ?? DateTime.now().millisecondsSinceEpoch,
      name: map['name']?.toString() ?? '',
      suhuMin: (map['suhuMin'] as num?)?.toDouble() ?? 20.0,
      suhuMax: (map['suhuMax'] as num?)?.toDouble() ?? 30.0,
      durasiSiram: (map['durasiSiram'] as num?)?.toInt() ?? 5,
      autoAktif: map['autoAktif'] as bool? ?? true,
      jamSiram: List<String>.from(map['jamSiram'] ?? const []),
      masaGelap: (map['masaGelap'] as num?)?.toInt() ?? 2,
      masaTerang: (map['masaTerang'] as num?)?.toInt() ?? 5,
      tglMulai: start,
      hariKe: hariKe,
      faseAwal: map['faseAwal']?.toString() ?? 'Gelap',
      jamMulai: map['jamMulai']?.toString() ?? '06:00',
      jamSelesai: map['jamSelesai']?.toString() ?? '18:00',
      jamMulaiH1: map['jamMulaiH1']?.toString() ?? '06:00',
      jumlahLampu: map['jumlahLampu']?.toString() ?? '1 Lampu',
    );
  }
}
