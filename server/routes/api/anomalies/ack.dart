import 'package:dart_frog/dart_frog.dart';
import 'package:livebox_monitor_server/services/livebox_monitor_service.dart';

Future<Response> onRequest(RequestContext context) async {
  if (context.request.method != HttpMethod.post) {
    return Response(statusCode: 405);
  }
  final service = context.read<LiveboxMonitorService>();
  final body = await context.request.json();
  if (body is! Map<String, dynamic>) {
    return Response.json(
      statusCode: 400,
      body: {'error': 'Corps JSON invalide'},
    );
  }

  if (body['all'] == true) {
    final count = service.acknowledgeAllAnomalies();
    return Response.json(body: {'acknowledged': count});
  }

  final id = (body['id'] as num?)?.toInt();
  if (id == null) {
    return Response.json(
      statusCode: 400,
      body: {'error': 'Paramètre id ou all=true requis'},
    );
  }

  final ok = service.acknowledgeAnomaly(id);
  return Response.json(
    statusCode: ok ? 200 : 404,
    body: {'acknowledged': ok, 'id': id},
  );
}
