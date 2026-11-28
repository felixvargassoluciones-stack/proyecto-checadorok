import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';
import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../core/supabase_service.dart';

// =============================================================================
// PUENTES JS INTEROP HACIA EL MOTOR NATIVO EN web/index.html
// =============================================================================
@JS('obtenerGpsMovil')
external JSPromise<JSString> _jsObtenerGpsMovil();

@JS('estamparMarcaAguaSelfie')
external JSPromise<JSString> _jsEstamparMarcaAgua(
  JSString base64Img,
  JSString linea1,
  JSString linea2,
  JSString linea3,
);

@JS('guardarChequeoOffline')
external JSPromise<JSBoolean> _jsGuardarChequeoOffline(JSString jsonRegistro);

@JS('obtenerChequeosOffline')
external JSPromise<JSString> _jsObtenerChequeosOffline();

@JS('eliminarChequeoOffline')
external JSPromise<JSBoolean> _jsEliminarChequeoOffline(JSString idLocal);

@JS('guardarCachePerfilMovil')
external void _jsGuardarCachePerfil(JSString pin, JSString jsonPerfil);

@JS('leerCachePerfilMovil')
external JSString _jsLeerCachePerfil(JSString pin);

@JS('navigator.userAgent')
external JSString get _jsUserAgent;

@JS('window.matchMedia')
external JSObject _jsMatchMedia(JSString query);

extension _MediaQueryExt on JSObject {
  external bool get matches;
}
class MovilPage extends StatefulWidget {
  const MovilPage({super.key});

  @override
  State<MovilPage> createState() => _MovilPageState();
}

class _MovilPageState extends State<MovilPage> {
  CameraController? _cameraController;
  final TextEditingController _pinController = TextEditingController();

  String _pinActual = '';
  bool _ocultarPin = true;
  bool _estaProcesando = false;
  bool _inicializandoCamara = false;
  bool _sincronizandoBoveda = false;
  int _pendientesOffline = 0;

  Timer? _relojTimer;
  Timer? _syncTimer;
  String _horaDigital = '00:00:00';
  String _fechaDigital = '';

  double? _ultimaLat;
  double? _ultimaLon;
  String _estadoGpsTexto = 'Buscando señal GPS...';
  bool _gpsListo = false;

  bool _mostrarTipIos = false;

  @override
  void initState() {
    super.initState();
    _iniciarReloj();
    _verificarEntornoIos();
    _actualizarContadorOffline();
    _intentarSincronizarPendientes();

    _syncTimer = Timer.periodic(const Duration(seconds: 12), (_) {
      _intentarSincronizarPendientes();
    });
  }

  @override
  void dispose() {
    _relojTimer?.cancel();
    _syncTimer?.cancel();
    _pinController.dispose();
    _cameraController?.dispose();
    super.dispose();
  }

  void _verificarEntornoIos() {
    try {
      final ua = _jsUserAgent.toDart.toLowerCase();
      final esIos = ua.contains('iphone') || ua.contains('ipad');
      final esStandalone = _jsMatchMedia('(display-mode: standalone)'.toJS).matches;
      if (esIos && !esStandalone && mounted) {
        setState(() => _mostrarTipIos = true);
      }
    } catch (_) {}
  }

  void _iniciarReloj() {
    _actualizarHora();
    _relojTimer = Timer.periodic(const Duration(seconds: 1), (_) => _actualizarHora());
  }

  void _actualizarHora() {
    final ahora = DateTime.now();
    if (!mounted) return;
    setState(() {
      _horaDigital =
          '${ahora.hour.toString().padLeft(2, '0')}:${ahora.minute.toString().padLeft(2, '0')}:${ahora.second.toString().padLeft(2, '0')}';
      _fechaDigital =
          '${ahora.day.toString().padLeft(2, '0')}/${ahora.month.toString().padLeft(2, '0')}/${ahora.year}';
    });
  }
  Future<void> _precalentarGps() async {
    try {
      final resStr = (await _jsObtenerGpsMovil().toDart).toDart;
      final data = jsonDecode(resStr) as Map<String, dynamic>;
      if (!mounted) return;
      if (data['ok'] == true && data['lat'] != null && data['lon'] != null) {
        setState(() {
          _ultimaLat = (data['lat'] as num).toDouble();
          _ultimaLon = (data['lon'] as num).toDouble();
          _gpsListo = true;
          _estadoGpsTexto =
              'GPS Activo (${_ultimaLat!.toStringAsFixed(5)}, ${_ultimaLon!.toStringAsFixed(5)})';
        });
      } else {
        setState(() {
          _gpsListo = false;
          _estadoGpsTexto = 'GPS sin señal (se registrará auditoría)';
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _gpsListo = false;
          _estadoGpsTexto = 'GPS no disponible';
        });
      }
    }
  }

  Future<void> _inicializarCamaraFrontal() async {
    if (_cameraController != null || _inicializandoCamara) return;
    setState(() => _inicializandoCamara = true);
    try {
      final camaras = await availableCameras();
      if (camaras.isEmpty) return;
      final camaraFrontal = camaras.firstWhere(
        (c) => c.lensDirection == CameraLensDirection.front,
        orElse: () => camaras.first,
      );
      _cameraController = CameraController(
        camaraFrontal,
        ResolutionPreset.medium,
        enableAudio: false,
      );
      await _cameraController!.initialize();
      if (mounted) setState(() {});
    } catch (e) {
      debugPrint('Error cámara móvil: $e');
    } finally {
      if (mounted) setState(() => _inicializandoCamara = false);
    }
  }

  void _apagarCamara() {
    if (_cameraController != null) {
      _cameraController!.dispose();
      _cameraController = null;
      if (mounted) setState(() {});
    }
  }

  void _agregarDigito(String digito) {
    if (_pinActual.length >= 4 || _estaProcesando) return;
    setState(() {
      _pinActual += digito;
      _pinController.text = _pinActual;
    });
    if (_pinActual.length == 1) {
      _inicializarCamaraFrontal();
      _precalentarGps();
    }
  }

  void _limpiarPin() {
    setState(() {
      _pinActual = '';
      _pinController.text = '';
    });
    _apagarCamara();
  }

  Future<Map<String, String>> _obtenerDatosTrabajador(String pin) async {
    try {
      final res = await SupabaseService.client
          .rpc('obtener_perfil_movil', params: {'p_pin_acceso': pin})
          .timeout(const Duration(seconds: 4));

      if (res is List && res.isNotEmpty) {
        final emp = Map<String, dynamic>.from(res.first);
        final perfil = {
          'nombre': (emp['nombre_completo'] ?? 'TRABAJADOR').toString().toUpperCase(),
          'nomina': (emp['numero_empleado'] ?? 'S/N').toString(),
        };
        _jsGuardarCachePerfil(pin.toJS, jsonEncode(perfil).toJS);
        return perfil;
      }
    } catch (_) {}

    try {
      final cacheStr = _jsLeerCachePerfil(pin.toJS).toDart;
      if (cacheStr.isNotEmpty) {
        final data = jsonDecode(cacheStr) as Map<String, dynamic>;
        return {
          'nombre': (data['nombre'] ?? 'TRABAJADOR PIN $pin').toString(),
          'nomina': (data['nomina'] ?? 'PIN-$pin').toString(),
        };
      }
    } catch (_) {}

    return {
      'nombre': 'TRABAJADOR EN RUTA',
      'nomina': 'PIN $pin',
    };
  }
  Future<void> _procesarMarcajeMovil() async {
    if (_pinActual.length != 4 || _estaProcesando) return;

    if (_cameraController == null || !_cameraController!.value.isInitialized) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('⚠️ Esperando cámara frontal. Intenta en un segundo.'),
          backgroundColor: Colors.orange,
        ),
      );
      return;
    }

    setState(() => _estaProcesando = true);

    try {
      final ahora = DateTime.now();
      final String fechaStr =
          '${ahora.day.toString().padLeft(2, '0')}/${ahora.month.toString().padLeft(2, '0')}/${ahora.year}';
      final String horaStr =
          '${ahora.hour.toString().padLeft(2, '0')}:${ahora.minute.toString().padLeft(2, '0')}:${ahora.second.toString().padLeft(2, '0')}';

      double? latFinal = _ultimaLat;
      double? lonFinal = _ultimaLon;
      try {
        final gpsStr = (await _jsObtenerGpsMovil().toDart).toDart;
        final gpsData = jsonDecode(gpsStr) as Map<String, dynamic>;
        if (gpsData['ok'] == true && gpsData['lat'] != null && gpsData['lon'] != null) {
          latFinal = (gpsData['lat'] as num).toDouble();
          lonFinal = (gpsData['lon'] as num).toDouble();
        }
      } catch (_) {}

      final perfil = await _obtenerDatosTrabajador(_pinActual);
      final String linea1 = '${perfil['nombre']} | NOM: ${perfil['nomina']} (PIN: $_pinActual)';
      final String linea2 = 'FECHA/HORA: $fechaStr $horaStr';
      final String linea3 = (latFinal != null && lonFinal != null)
          ? 'GPS: ${latFinal.toStringAsFixed(6)}, ${lonFinal.toStringAsFixed(6)}'
          : 'GPS: SIN SENAL SATELITAL';

      String base64Estampada = '';
      try {
        final XFile fotoCruda = await _cameraController!.takePicture();
        final Uint8List bytesCrudos = await fotoCruda.readAsBytes();
        final String base64Crudo = base64Encode(bytesCrudos);

        base64Estampada = (await _jsEstamparMarcaAgua(
          base64Crudo.toJS,
          linea1.toJS,
          linea2.toJS,
          linea3.toJS,
        ).toDart)
            .toDart;
      } catch (eCam) {
        debugPrint('Error capturando/estampando selfie: $eCam');
      }

      final String idLocal = '${ahora.millisecondsSinceEpoch}_$_pinActual';
      final String isoDispositivo = ahora.toUtc().toIso8601String();

      bool enviadoEnLinea = false;
      String nombreRespuesta = perfil['nombre'] ?? 'Trabajador';
      String eventoRespuesta = 'REGISTRO';

      try {
        String urlSelfie = 'EMPTY';
        if (base64Estampada.isNotEmpty) {
          final Uint8List bytesFinales = base64Decode(base64Estampada);
          final String rutaStorage = 'movil/$idLocal.jpg';
          await SupabaseService.storage
              .from('asistencias_selfies')
              .uploadBinary(
                rutaStorage,
                bytesFinales,
                fileOptions: const FileOptions(contentType: 'image/jpeg'),
              )
              .timeout(const Duration(seconds: 8));

          urlSelfie = SupabaseService.storage
              .from('asistencias_selfies')
              .getPublicUrl(rutaStorage);
        }

        final List<dynamic> respuestaRpc = await SupabaseService.client
            .rpc(
              'registrar_marcaje_movil',
              params: {
                'p_pin_acceso': _pinActual,
                'p_selfie_url': urlSelfie,
                'p_dispositivo_info': 'Checador Móvil PWA (GPS + Watermark)',
                'p_latitud': latFinal,
                'p_longitud': lonFinal,
                'p_fecha_hora_dispositivo': isoDispositivo,
              },
            )
            .timeout(const Duration(seconds: 8));

        if (respuestaRpc.isNotEmpty) {
          final Map<String, dynamic> res = Map<String, dynamic>.from(respuestaRpc.first);
          final String status = res['status_operacion'] ?? 'ERROR';
          final String mensaje = res['mensaje_pantalla'] ?? '';
          eventoRespuesta = res['evento_detectado'] ?? 'ASISTENCIA';

          if (status == 'ERROR') {
            if (!mounted) return;
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text(mensaje), backgroundColor: Colors.red.shade700),
            );
            _limpiarPin();
            return;
          }

          nombreRespuesta = mensaje;
          enviadoEnLinea = true;
        }
      } catch (_) {
        enviadoEnLinea = false;
      }

      if (!enviadoEnLinea) {
        final paqueteOffline = {
          'id_local': idLocal,
          'pin_acceso': _pinActual,
          'base64_foto': base64Estampada,
          'latitud': latFinal,
          'longitud': lonFinal,
          'fecha_hora_dispositivo': isoDispositivo,
        };
        await _jsGuardarChequeoOffline(jsonEncode(paqueteOffline).toJS).toDart;
        await _actualizarContadorOffline();
      }

      if (!mounted) return;
      _mostrarDialogoConfirmacion(
        nombre: nombreRespuesta,
        evento: eventoRespuesta,
        hora: '$horaStr hrs',
        enLinea: enviadoEnLinea,
        tieneGps: latFinal != null && lonFinal != null,
      );
      _limpiarPin();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error inesperado: $e'), backgroundColor: Colors.red),
        );
      }
      _apagarCamara();
    } finally {
      if (mounted) setState(() => _estaProcesando = false);
    }
  }
  Future<void> _actualizarContadorOffline() async {
    try {
      final raw = (await _jsObtenerChequeosOffline().toDart).toDart;
      final List<dynamic> lista = jsonDecode(raw);
      if (mounted) setState(() => _pendientesOffline = lista.length);
    } catch (_) {}
  }

  Future<void> _intentarSincronizarPendientes() async {
    if (_sincronizandoBoveda) return;
    _sincronizandoBoveda = true;
    try {
      final raw = (await _jsObtenerChequeosOffline().toDart).toDart;
      final List<dynamic> lista = jsonDecode(raw);
      if (lista.isEmpty) {
        if (mounted && _pendientesOffline != 0) setState(() => _pendientesOffline = 0);
        return;
      }

      for (final item in lista) {
        final reg = Map<String, dynamic>.from(item);
        final String idLocal = reg['id_local'].toString();
        final String pin = reg['pin_acceso'].toString();
        final String b64 = (reg['base64_foto'] ?? '').toString();
        final double? lat = reg['latitud'] != null ? (reg['latitud'] as num).toDouble() : null;
        final double? lon = reg['longitud'] != null ? (reg['longitud'] as num).toDouble() : null;
        final String isoDisp = reg['fecha_hora_dispositivo'].toString();

        String urlSelfie = 'EMPTY';
        if (b64.isNotEmpty) {
          final Uint8List bytes = base64Decode(b64);
          final String ruta = 'movil/$idLocal.jpg';
          await SupabaseService.storage.from('asistencias_selfies').uploadBinary(
                ruta,
                bytes,
                fileOptions: const FileOptions(contentType: 'image/jpeg', upsert: true),
              );
          urlSelfie = SupabaseService.storage.from('asistencias_selfies').getPublicUrl(ruta);
        }

        await SupabaseService.client.rpc(
          'registrar_marcaje_movil',
          params: {
            'p_pin_acceso': pin,
            'p_selfie_url': urlSelfie,
            'p_dispositivo_info': 'Checador Móvil PWA (Sincronizado Offline)',
            'p_latitud': lat,
            'p_longitud': lon,
            'p_fecha_hora_dispositivo': isoDisp,
          },
        );

        await _jsEliminarChequeoOffline(idLocal.toJS).toDart;
      }

      await _actualizarContadorOffline();
    } catch (_) {
    } finally {
      _sincronizandoBoveda = false;
    }
  }

  void _mostrarDialogoConfirmacion({
    required String nombre,
    required String evento,
    required String hora,
    required bool enLinea,
    required bool tieneGps,
  }) {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Row(
          children: [
            Icon(
              enLinea ? Icons.check_circle : Icons.cloud_queue,
              color: enLinea ? Colors.teal : Colors.amber.shade800,
              size: 32,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                enLinea ? '¡Asistencia Enviada!' : 'Guardado en Teléfono',
                style: TextStyle(
                  color: enLinea ? Colors.teal.shade800 : Colors.amber.shade900,
                  fontWeight: FontWeight.bold,
                  fontSize: 20,
                ),
              ),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Hola $nombre,',
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Color(0xFF1E293B)),
            ),
            const SizedBox(height: 10),
            Text(
              enLinea
                  ? 'Tu $evento quedó registrada en el servidor a las $hora.'
                  : 'No hay señal de internet en este momento. Tu evidencia fotográfica y hora ($hora) quedaron protegidas en el teléfono y se subirán automáticamente en cuanto detecte señal.',
              style: const TextStyle(fontSize: 15, height: 1.4, color: Colors.black87),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Icon(
                  tieneGps ? Icons.location_on : Icons.location_off,
                  size: 16,
                  color: tieneGps ? Colors.teal : Colors.orange,
                ),
                const SizedBox(width: 6),
                Text(
                  tieneGps ? 'Ubicación GPS adjunta' : 'Sin señal GPS satelital',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                    color: tieneGps ? Colors.teal.shade700 : Colors.orange.shade800,
                  ),
                ),
              ],
            ),
          ],
        ),
        actions: [
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.teal,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            ),
            onPressed: () {
              Navigator.of(context).pop();
              _apagarCamara();
            },
            child: const Text('Aceptar', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
  }
  Widget _buildTecladoNumerico() {
    final List<List<String>> filas = [
      ['1', '2', '3'],
      ['4', '5', '6'],
      ['7', '8', '9'],
      ['C', '0', '⌫'],
    ];

    return Column(
      children: filas.map((fila) {
        return Expanded(
          child: Padding(
            padding: const EdgeInsets.only(bottom: 8.0),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: fila.map((boton) {
                final bool esEspecial = boton == 'C' || boton == '⌫';
                return Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4.0),
                    child: ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: esEspecial ? const Color(0xFF334155) : Colors.white,
                        elevation: 0,
                        padding: EdgeInsets.zero,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                          side: const BorderSide(color: Color(0xFFCBD5E1)),
                        ),
                      ),
                      onPressed: () {
                        if (boton == 'C') {
                          _limpiarPin();
                        } else if (boton == '⌫') {
                          if (_pinActual.isNotEmpty) {
                            setState(() {
                              _pinActual = _pinActual.substring(0, _pinActual.length - 1);
                              _pinController.text = _pinActual;
                            });
                            if (_pinActual.isEmpty) _apagarCamara();
                          }
                        } else {
                          _agregarDigito(boton);
                        }
                      },
                      child: Text(
                        boton,
                        style: TextStyle(
                          fontSize: 22,
                          fontWeight: FontWeight.bold,
                          color: esEspecial ? Colors.white : const Color(0xFF0F172A),
                        ),
                      ),
                    ),
                  ),
                );
              }).toList(),
            ),
          ),
        );
      }).toList(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bool camaraLista = _cameraController != null && _cameraController!.value.isInitialized;
    final bool sePuedeRegistrar = _pinActual.length == 4 && camaraLista && !_estaProcesando;

    return Scaffold(
      backgroundColor: const Color(0xFFF1F5F9),
      body: SafeArea(
        child: _estaProcesando
            ? const Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CircularProgressIndicator(color: Colors.teal),
                    SizedBox(height: 16),
                    Text(
                      'Capturando GPS y Selfie...',
                      style: TextStyle(fontWeight: FontWeight.bold, color: Color(0xFF1E293B)),
                    ),
                  ],
                ),
              )
            : Column(
                children: [
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 16),
                    decoration: const BoxDecoration(
                      color: Color(0xFF0F172A),
                      borderRadius: BorderRadius.only(
                        bottomLeft: Radius.circular(20),
                        bottomRight: Radius.circular(20),
                      ),
                    ),
                    child: Column(
                      children: [
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            const Row(
                              children: [
                                Icon(Icons.directions_car_filled, color: Colors.tealAccent, size: 18),
                                SizedBox(width: 6),
                                Text(
                                  'CHECADOR EN RUTA',
                                  style: TextStyle(
                                    color: Colors.white,
                                    fontWeight: FontWeight.bold,
                                    fontSize: 13,
                                    letterSpacing: 1,
                                  ),
                                ),
                              ],
                            ),
                            if (_pendientesOffline > 0)
                              GestureDetector(
                                onTap: _intentarSincronizarPendientes,
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                  decoration: BoxDecoration(
                                    color: Colors.amber.shade700,
                                    borderRadius: BorderRadius.circular(12),
                                  ),
                                  child: Text(
                                    '⏳ $_pendientesOffline pendiente(s)',
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 11,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          _horaDigital,
                          style: const TextStyle(
                            fontSize: 32,
                            fontWeight: FontWeight.bold,
                            color: Colors.white,
                            letterSpacing: 2,
                          ),
                        ),
                        Text(
                          _fechaDigital,
                          style: const TextStyle(fontSize: 12, color: Colors.white60),
                        ),
                        const SizedBox(height: 10),
                        Container(
                          width: 112,
                          height: 112,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: camaraLista ? Colors.tealAccent : Colors.white24,
                              width: 3,
                            ),
                          ),
                          child: ClipOval(
                            child: _inicializandoCamara
                                ? const Padding(
                                    padding: EdgeInsets.all(28.0),
                                    child: CircularProgressIndicator(color: Colors.tealAccent),
                                  )
                                : (camaraLista
                                    ? CameraPreview(_cameraController!)
                                    : Container(
                                        color: const Color(0xFF1E293B),
                                        child: const Icon(
                                          Icons.photo_camera_front_outlined,
                                          color: Colors.white38,
                                          size: 44,
                                        ),
                                      )),
                          ),
                        ),
                        const SizedBox(height: 8),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(
                              _gpsListo ? Icons.gps_fixed : Icons.gps_not_fixed,
                              size: 14,
                              color: _gpsListo ? Colors.tealAccent : Colors.amber,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              _pinActual.isEmpty ? 'Ingresa tu PIN para activar cámara y GPS' : _estadoGpsTexto,
                              style: TextStyle(
                                fontSize: 11,
                                color: _gpsListo ? Colors.tealAccent : Colors.white70,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  if (_mostrarTipIos)
                    Container(
                      margin: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                      decoration: BoxDecoration(
                        color: Colors.teal.shade50,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: Colors.teal.shade200),
                      ),
                      child: Row(
                        children: [
                          const Icon(Icons.ios_share, color: Colors.teal, size: 18),
                          const SizedBox(width: 8),
                          const Expanded(
                            child: Text(
                              'iPhone: Toca "Compartir" abajo y luego "Agregar a inicio" para usar sin conexión.',
                              style: TextStyle(fontSize: 11, color: Color(0xFF0F172A)),
                            ),
                          ),
                          IconButton(
                            icon: const Icon(Icons.close, size: 16),
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(),
                            onPressed: () => setState(() => _mostrarTipIos = false),
                          ),
                        ],
                      ),
                    ),

                  Expanded(
                    child: Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 440),
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(20, 12, 20, 14),
                          child: Column(
                            children: [
                              TextField(
                                controller: _pinController,
                                readOnly: true,
                                obscureText: _ocultarPin,
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontSize: 26,
                                  letterSpacing: _ocultarPin ? 16 : 6,
                                  fontWeight: FontWeight.bold,
                                ),
                                decoration: InputDecoration(
                                  hintText: '••••',
                                  hintStyle: const TextStyle(color: Colors.black26, letterSpacing: 16),
                                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                                  filled: true,
                                  fillColor: Colors.white,
                                  isDense: true,
                                  contentPadding: const EdgeInsets.symmetric(vertical: 10),
                                  suffixIcon: IconButton(
                                    icon: Icon(
                                      _ocultarPin ? Icons.visibility_off : Icons.visibility,
                                      color: Colors.blueGrey,
                                    ),
                                    onPressed: () => setState(() => _ocultarPin = !_ocultarPin),
                                  ),
                                ),
                              ),
                              const SizedBox(height: 10),
                              Expanded(child: _buildTecladoNumerico()),
                              const SizedBox(height: 4),
                              SizedBox(
                                width: double.infinity,
                                child: ElevatedButton.icon(
                                  style: ElevatedButton.styleFrom(
                                    backgroundColor: Colors.teal.shade700,
                                    disabledBackgroundColor: Colors.grey.shade300,
                                    padding: const EdgeInsets.symmetric(vertical: 15),
                                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                                  ),
                                  icon: Icon(
                                    Icons.my_location,
                                    color: sePuedeRegistrar ? Colors.white : Colors.grey,
                                  ),
                                  label: Text(
                                    camaraLista
                                        ? 'CHECAR ASISTENCIA (GPS + SELFIE)'
                                        : 'INGRESA TU PIN DE 4 DÍGITOS',
                                    style: TextStyle(
                                      fontSize: 14,
                                      fontWeight: FontWeight.bold,
                                      color: sePuedeRegistrar ? Colors.white : Colors.grey.shade600,
                                    ),
                                  ),
                                  onPressed: sePuedeRegistrar ? _procesarMarcajeMovil : null,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}
