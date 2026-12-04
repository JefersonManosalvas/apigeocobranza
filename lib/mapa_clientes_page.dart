import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';

import 'services/login.dart';
import 'services/socios.dart';

class MapaClientesPage extends StatefulWidget {
  const MapaClientesPage({
    super.key,
    required this.loginResult,
    this.sociosService,
  });

  final LoginResult loginResult;
  final SociosService? sociosService;

  @override
  State<MapaClientesPage> createState() => _MapaClientesPageState();
}

class _MapaClientesPageState extends State<MapaClientesPage> {
  static const _navy = Color(0xFF102E5A);
  static const _blue = Color(0xFF087DFA);
  static const _maxRouteCoordinates = 100;

  late final SociosService _sociosService;
  late Future<List<Socio>> _sociosFuture;
  MapController _mapController = MapController();
  final http.Client _routeClient = http.Client();
  StreamSubscription<Position>? _locationSubscription;
  String? _selectedSocioId;
  String? _selectedAreaKey;
  LatLng? _deviceLocation;
  List<Socio>? _routeStops;
  List<LatLng>? _routeGeometry;
  bool _isLocating = false;
  bool _isRouting = false;
  bool _mapReady = false;

  @override
  void initState() {
    super.initState();
    _sociosService = widget.sociosService ?? SociosService();
    _cargarSocios();
    unawaited(_obtainDeviceLocation());
  }

  @override
  void dispose() {
    unawaited(_locationSubscription?.cancel());
    _sociosService.dispose();
    _routeClient.close();
    super.dispose();
  }

  void _cargarSocios() {
    _selectedAreaKey = null;
    _selectedSocioId = null;
    _sociosFuture = _sociosService.obtenerSocios(widget.loginResult.token);
  }

  void _selectArea(String? key) {
    if (_selectedAreaKey == key || _isRouting || _routeGeometry != null) return;
    setState(() {
      _mapController = MapController();
      _mapReady = false;
      _selectedAreaKey = key;
      _selectedSocioId = null;
      _routeStops = null;
      _routeGeometry = null;
    });
  }

  Future<LatLng?> _obtainDeviceLocation() async {
    if (_isLocating) return _deviceLocation;

    setState(() => _isLocating = true);
    try {
      if (!await Geolocator.isLocationServiceEnabled()) {
        _showMessage(
          'Activa la ubicación del dispositivo e inténtalo de nuevo.',
        );
        return null;
      }

      var permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }
      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        _showMessage(
          'Se necesita permiso de ubicación para mostrar tu posición.',
        );
        return null;
      }

      final position = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          timeLimit: Duration(seconds: 20),
        ),
      );
      if (!mounted) return null;

      final location = LatLng(position.latitude, position.longitude);
      setState(() {
        _deviceLocation = location;
      });
      return location;
    } on LocationServiceDisabledException {
      if (mounted) {
        _showMessage(
          'Activa la ubicación del dispositivo e inténtalo de nuevo.',
        );
      }
      return null;
    } on PermissionDeniedException {
      if (mounted) {
        _showMessage(
          'Se necesita permiso de ubicación para mostrar tu posición.',
        );
      }
      return null;
    } on TimeoutException {
      if (mounted) _showMessage('No se pudo obtener la ubicación a tiempo.');
      return null;
    } on PlatformException catch (error) {
      if (mounted) {
        _showMessage(
          'No se pudo obtener la ubicación: ${error.message ?? error.code}',
        );
      }
      return null;
    } on MissingPluginException {
      if (mounted) {
        _showMessage('La ubicación no está disponible en este dispositivo.');
      }
      return null;
    } finally {
      if (mounted) setState(() => _isLocating = false);
    }
  }

  Future<void> _startRoute(List<Socio> socios) async {
    if (_isRouting || _routeGeometry != null) return;

    final areaKey = _selectedAreaKey;
    setState(() => _isRouting = true);
    try {
      final origin = await _obtainDeviceLocation();
      if (!mounted || origin == null || areaKey != _selectedAreaKey) return;

      final stops = _orderStopsByDistance(origin, socios);
      final waypoints = [origin, ...stops.map(_locationOf)];
      final geometry = await _getRouteGeometry(waypoints);
      if (!mounted || areaKey != _selectedAreaKey) return;
      setState(() {
        _routeStops = stops;
        _routeGeometry = geometry;
        _selectedSocioId = null;
      });
      _startLocationTracking();
      _fitMapToPoints(geometry);
    } on _RouteException catch (error) {
      if (mounted && areaKey == _selectedAreaKey) {
        _showMessage(error.message);
      }
    } finally {
      if (mounted) setState(() => _isRouting = false);
    }
  }

  void _startLocationTracking() {
    _locationSubscription =
        Geolocator.getPositionStream(
          locationSettings: const LocationSettings(
            accuracy: LocationAccuracy.bestForNavigation,
            distanceFilter: 5,
          ),
        ).listen(
          (position) {
            if (!mounted) return;
            final location = LatLng(position.latitude, position.longitude);
            setState(() => _deviceLocation = location);
            if (_mapReady) {
              final currentZoom = _mapController.camera.zoom;
              _mapController.move(
                location,
                currentZoom < 16 ? 16 : currentZoom,
              );
            }
          },
          onError: (Object error) {
            if (mounted) {
              _showMessage('No se pudo actualizar la ubicación: $error');
            }
          },
        );
  }

  Future<void> _stopRoute() async {
    final subscription = _locationSubscription;
    _locationSubscription = null;
    await subscription?.cancel();
    if (!mounted) return;
    setState(() {
      _routeStops = null;
      _routeGeometry = null;
      _selectedSocioId = null;
    });
  }

  void _fitMapToPoints(List<LatLng> points) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_mapReady || points.isEmpty) return;
      final firstPoint = points.first;
      final sameLocation = points.every(
        (point) =>
            point.latitude == firstPoint.latitude &&
            point.longitude == firstPoint.longitude,
      );
      if (sameLocation) {
        _mapController.move(firstPoint, 16);
      } else {
        _mapController.fitCamera(
          CameraFit.bounds(
            bounds: LatLngBounds.fromPoints(points),
            padding: const EdgeInsets.all(72),
            maxZoom: 16,
          ),
        );
      }
    });
  }

  List<Socio> _orderStopsByDistance(LatLng origin, List<Socio> socios) {
    final remaining = List<Socio>.of(socios);
    final ordered = <Socio>[];
    final distance = const Distance();
    var current = origin;

    while (remaining.isNotEmpty) {
      var nearestIndex = 0;
      var nearestDistance = distance.as(
        LengthUnit.Meter,
        current,
        _locationOf(remaining.first),
      );
      for (var index = 1; index < remaining.length; index++) {
        final candidateDistance = distance.as(
          LengthUnit.Meter,
          current,
          _locationOf(remaining[index]),
        );
        if (candidateDistance < nearestDistance) {
          nearestIndex = index;
          nearestDistance = candidateDistance;
        }
      }

      final nearest = remaining.removeAt(nearestIndex);
      ordered.add(nearest);
      current = _locationOf(nearest);
    }
    return ordered;
  }

  LatLng _locationOf(Socio socio) => LatLng(socio.latitud!, socio.longitud!);

  Future<List<LatLng>> _getRouteGeometry(List<LatLng> waypoints) async {
    final geometry = <LatLng>[];
    var start = 0;

    while (start < waypoints.length - 1) {
      final lastWaypoint = waypoints.length - 1;
      final end = start + _maxRouteCoordinates - 1 < lastWaypoint
          ? start + _maxRouteCoordinates - 1
          : lastWaypoint;
      final segment = waypoints.sublist(start, end + 1);
      geometry.addAll(await _getRouteSegment(segment));
      start = end;
    }
    return geometry;
  }

  Future<List<LatLng>> _getRouteSegment(List<LatLng> waypoints) async {
    final coordinates = waypoints
        .map((point) => '${point.longitude},${point.latitude}')
        .join(';');
    final uri = Uri.https(
      'router.project-osrm.org',
      '/route/v1/driving/$coordinates',
      {'overview': 'full', 'geometries': 'geojson', 'steps': 'false'},
    );

    late final http.Response response;
    try {
      response = await _routeClient
          .get(uri, headers: const {'Accept': 'application/json'})
          .timeout(const Duration(seconds: 30));
    } on TimeoutException {
      throw const _RouteException('El servicio de rutas tardó demasiado.');
    } on http.ClientException catch (error) {
      throw _RouteException('No se pudo conectar al servicio de rutas: $error');
    }

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _RouteException(
        'El servicio de rutas respondió con error (${response.statusCode}).',
      );
    }

    late final dynamic decoded;
    try {
      decoded = jsonDecode(response.body);
    } on FormatException {
      throw const _RouteException(
        'El servicio de rutas devolvió datos inválidos.',
      );
    }
    if (decoded is! Map<String, dynamic> || decoded['code'] != 'Ok') {
      final message = decoded is Map ? decoded['message'] : null;
      throw _RouteException(
        message is String && message.isNotEmpty
            ? 'No se pudo trazar la ruta: $message'
            : 'No se pudo trazar la ruta entre estas ubicaciones.',
      );
    }

    final routes = decoded['routes'];
    if (routes is! List || routes.isEmpty || routes.first is! Map) {
      throw const _RouteException('El servicio no encontró una ruta.');
    }
    final route = routes.first as Map;
    final routeGeometry = route['geometry'];
    final rawCoordinates = routeGeometry is Map
        ? routeGeometry['coordinates']
        : null;
    if (rawCoordinates is! List || rawCoordinates.isEmpty) {
      throw const _RouteException('El servicio devolvió una ruta vacía.');
    }

    final points = <LatLng>[];
    for (final coordinate in rawCoordinates) {
      if (coordinate is! List ||
          coordinate.length < 2 ||
          coordinate[0] is! num ||
          coordinate[1] is! num) {
        throw const _RouteException('El servicio devolvió una ruta inválida.');
      }
      points.add(
        LatLng(
          (coordinate[1] as num).toDouble(),
          (coordinate[0] as num).toDouble(),
        ),
      );
    }
    return points;
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  void _ocultarNombre() {
    if (_selectedSocioId == null) return;
    setState(() => _selectedSocioId = null);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF3F7FC),
      body: SafeArea(
        child: Column(
          children: [
            _buildHeader(context),
            Expanded(
              child: FutureBuilder<List<Socio>>(
                future: _sociosFuture,
                builder: (context, snapshot) {
                  if (snapshot.connectionState == ConnectionState.waiting) {
                    return const Center(child: CircularProgressIndicator());
                  }

                  if (snapshot.hasError) {
                    return _buildError(snapshot.error!);
                  }

                  final socios = (snapshot.data ?? const <Socio>[])
                      .where(_tieneCoordenadasValidas)
                      .toList(growable: false);
                  if (socios.isEmpty) {
                    return const Center(
                      child: Padding(
                        padding: EdgeInsets.all(24),
                        child: Text(
                          'No hay clientes con coordenadas válidas para mostrar.',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: _navy),
                        ),
                      ),
                    );
                  }

                  final areas = _groupSociosByArea(socios);
                  final matchingAreas = areas.where(
                    (area) => area.key == _selectedAreaKey,
                  );
                  final selectedArea = matchingAreas.isEmpty
                      ? null
                      : matchingAreas.first;
                  final visibleSocios = selectedArea?.socios ?? socios;
                  final routeStops = _routeStops;
                  final routeGeometry = _routeGeometry;
                  final routeActive = routeGeometry != null;
                  final routeOrder = routeStops == null
                      ? const <String, int>{}
                      : {
                          for (
                            var index = 0;
                            index < routeStops.length;
                            index++
                          )
                            routeStops[index].id: index + 1,
                        };
                  final mapPoints =
                      routeGeometry ??
                      [
                        ...visibleSocios.map(_locationOf),
                        if (_deviceLocation != null) _deviceLocation!,
                      ];
                  final markers = <Marker>[
                    ...visibleSocios.map(
                      (socio) =>
                          _buildMarker(socio, routeOrder: routeOrder[socio.id]),
                    ),
                    if (_deviceLocation != null)
                      _buildDeviceLocationMarker(_deviceLocation!),
                  ];

                  return Column(
                    children: [
                      _buildAreaSelector(
                        areas,
                        socios.length,
                        enabled: !routeActive && !_isRouting,
                      ),
                      Expanded(
                        child: Stack(
                          children: [
                            FlutterMap(
                              key: ValueKey(_selectedAreaKey ?? 'all-areas'),
                              mapController: _mapController,
                              options: _mapOptions(mapPoints),
                              children: [
                                TileLayer(
                                  urlTemplate:
                                      'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                                  userAgentPackageName:
                                      'com.example.geocobranza',
                                ),
                                if (routeGeometry != null)
                                  PolylineLayer(
                                    polylines: [
                                      Polyline(
                                        points: routeGeometry,
                                        color: _blue,
                                        strokeWidth: 5,
                                      ),
                                    ],
                                  ),
                                MarkerLayer(markers: markers),
                                const RichAttributionWidget(
                                  attributions: [
                                    TextSourceAttribution(
                                      '© OpenStreetMap contributors',
                                    ),
                                  ],
                                ),
                              ],
                            ),
                            Positioned(
                              left: 16,
                              right: 16,
                              bottom: 18,
                              child: Center(
                                child: routeActive
                                    ? ElevatedButton.icon(
                                        onPressed: _stopRoute,
                                        icon: const Icon(Icons.stop),
                                        label: const Text('Detener Ruta'),
                                        style: ElevatedButton.styleFrom(
                                          backgroundColor: _blue,
                                          foregroundColor: Colors.white,
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 24,
                                            vertical: 14,
                                          ),
                                          elevation: 5,
                                        ),
                                      )
                                    : ElevatedButton.icon(
                                        onPressed: _isRouting || _isLocating
                                            ? null
                                            : () => _startRoute(visibleSocios),
                                        icon: _isRouting
                                            ? const SizedBox(
                                                width: 18,
                                                height: 18,
                                                child:
                                                    CircularProgressIndicator(
                                                      strokeWidth: 2,
                                                      color: Colors.white,
                                                    ),
                                              )
                                            : const Icon(Icons.route),
                                        label: Text(
                                          _isRouting
                                              ? 'Trazando ruta...'
                                              : 'Iniciar Ruta',
                                        ),
                                        style: ElevatedButton.styleFrom(
                                          backgroundColor: _blue,
                                          foregroundColor: Colors.white,
                                          disabledBackgroundColor: _blue
                                              .withValues(alpha: 0.65),
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 24,
                                            vertical: 14,
                                          ),
                                          elevation: 5,
                                        ),
                                      ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildAreaSelector(
    List<_SociosArea> areas,
    int totalSocios, {
    required bool enabled,
  }) {
    final selectedAll = _selectedAreaKey == null;

    return Container(
      width: double.infinity,
      color: Colors.white,
      padding: const EdgeInsets.fromLTRB(14, 8, 14, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Clientes por ciudad y parroquia',
            style: TextStyle(
              color: _navy,
              fontSize: 13,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 8),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                ChoiceChip(
                  label: Text('Todos ($totalSocios)'),
                  selected: selectedAll,
                  onSelected: enabled ? (_) => _selectArea(null) : null,
                ),
                for (final area in areas) ...[
                  const SizedBox(width: 8),
                  ChoiceChip(
                    label: Text(
                      '${area.ciudad} · ${area.parroquia} (${area.socios.length})',
                    ),
                    selected: _selectedAreaKey == area.key,
                    onSelected: enabled ? (_) => _selectArea(area.key) : null,
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  List<_SociosArea> _groupSociosByArea(List<Socio> socios) {
    final areasByKey = <String, _SociosArea>{};

    for (final socio in socios) {
      final ciudad = _displayAreaName(socio.ciudad, 'Sin ciudad');
      final parroquia = _displayAreaName(socio.parroquia, 'Sin parroquia');
      final key =
          '${_normalizeAreaName(ciudad)}\u0000${_normalizeAreaName(parroquia)}';
      final area = areasByKey.putIfAbsent(
        key,
        () => _SociosArea(key: key, ciudad: ciudad, parroquia: parroquia),
      );
      area.socios.add(socio);
    }

    final areas = areasByKey.values.toList()
      ..sort((first, second) {
        final cityComparison = first.ciudad.toLowerCase().compareTo(
          second.ciudad.toLowerCase(),
        );
        if (cityComparison != 0) return cityComparison;
        return first.parroquia.toLowerCase().compareTo(
          second.parroquia.toLowerCase(),
        );
      });
    return areas;
  }

  String _displayAreaName(String value, String fallback) {
    final name = value.trim().replaceAll(RegExp(r'\s+'), ' ');
    return name.isEmpty ? fallback : name;
  }

  String _normalizeAreaName(String value) {
    return value.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
  }

  Widget _buildHeader(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 4, 16, 8),
      child: SizedBox(
        height: 48,
        child: Row(
          children: [
            IconButton(
              onPressed: () => Navigator.of(context).maybePop(),
              icon: const Icon(Icons.arrow_back, color: _navy),
              tooltip: 'Volver',
            ),
            const Expanded(
              child: Text(
                'Mapa de clientes',
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: _navy,
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            const SizedBox(width: 48),
          ],
        ),
      ),
    );
  }

  Marker _buildMarker(Socio socio, {int? routeOrder}) {
    final selected = _selectedSocioId == socio.id;

    return Marker(
      point: LatLng(socio.latitud!, socio.longitud!),
      width: routeOrder == null ? 56 : 42,
      height: routeOrder == null ? 52 : 42,
      alignment: Alignment.bottomCenter,
      child: Stack(
        clipBehavior: Clip.none,
        alignment: Alignment.bottomCenter,
        children: [
          Positioned(
            left: -67,
            bottom: 40,
            width: 190,
            child: IgnorePointer(
              child: AnimatedOpacity(
                opacity: selected ? 1 : 0,
                duration: const Duration(milliseconds: 220),
                child: Container(
                  alignment: Alignment.center,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(9),
                    boxShadow: const [
                      BoxShadow(
                        color: Color(0x33000000),
                        blurRadius: 8,
                        offset: Offset(0, 2),
                      ),
                    ],
                  ),
                  child: Text(
                    socio.nombre,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: _navy,
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
            ),
          ),
          GestureDetector(
            onTap: () => setState(() => _selectedSocioId = socio.id),
            child: routeOrder == null
                ? const Icon(
                    Icons.location_pin,
                    color: Color(0xFFE53935),
                    size: 38,
                  )
                : Container(
                    width: 32,
                    height: 32,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: _navy,
                      shape: BoxShape.circle,
                      border: Border.all(color: Colors.white, width: 2),
                      boxShadow: const [
                        BoxShadow(color: Color(0x55000000), blurRadius: 5),
                      ],
                    ),
                    child: Text(
                      '$routeOrder',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  Marker _buildDeviceLocationMarker(LatLng location) {
    return Marker(
      point: location,
      width: 26,
      height: 26,
      child: Container(
        decoration: BoxDecoration(
          color: _blue,
          shape: BoxShape.circle,
          border: Border.all(color: Colors.white, width: 3),
          boxShadow: const [BoxShadow(color: Color(0x55000000), blurRadius: 6)],
        ),
      ),
    );
  }

  MapOptions _mapOptions(List<LatLng> points) {
    final firstPoint = points.first;
    final sameLocation = points.every(
      (point) =>
          point.latitude == firstPoint.latitude &&
          point.longitude == firstPoint.longitude,
    );

    return MapOptions(
      initialCenter: firstPoint,
      initialZoom: 14,
      initialCameraFit: sameLocation
          ? null
          : CameraFit.bounds(
              bounds: LatLngBounds.fromPoints(points),
              padding: const EdgeInsets.all(56),
              maxZoom: 15,
            ),
      onMapReady: () => _mapReady = true,
      onTap: (tapPosition, point) => _ocultarNombre(),
      onPositionChanged: (camera, hasGesture) {
        if (hasGesture) _ocultarNombre();
      },
    );
  }

  bool _tieneCoordenadasValidas(Socio socio) {
    final latitud = socio.latitud;
    final longitud = socio.longitud;
    return latitud != null &&
        longitud != null &&
        latitud.abs() <= 90 &&
        longitud.abs() <= 180;
  }

  Widget _buildError(Object error) {
    final message = error is SociosException ? error.message : error.toString();

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.cloud_off, color: Color(0xFF7C8DA3), size: 42),
            const SizedBox(height: 12),
            Text(
              message,
              textAlign: TextAlign.center,
              style: const TextStyle(color: _navy),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: () => setState(_cargarSocios),
              icon: const Icon(Icons.refresh),
              label: const Text('Reintentar'),
            ),
          ],
        ),
      ),
    );
  }
}

class _RouteException implements Exception {
  const _RouteException(this.message);

  final String message;
}

class _SociosArea {
  _SociosArea({
    required this.key,
    required this.ciudad,
    required this.parroquia,
  });

  final String key;
  final String ciudad;
  final String parroquia;
  final List<Socio> socios = [];
}
