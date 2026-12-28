import 'package:camaras_tv/registro.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('el registro quita usuario y clave de las direcciones', () {
    final t = Registro.limpiar(
        'Playing: rtsp://admin:Cl%40ve99@192.168.1.64:554/Streaming/Channels/102');
    expect(t, 'Playing: rtsp://***@192.168.1.64:554/Streaming/Channels/102');
    expect(t, isNot(contains('admin')));
    expect(t, isNot(contains('Cl%40ve99')));
  });

  test('el registro quita los secretos sueltos, pero no los muy cortos', () {
    final t = Registro.limpiar(
        'clave Secreta1 en el texto, IP 192.168.1.1', {'Secreta1', '1'});
    expect(t, 'clave *** en el texto, IP 192.168.1.1');
  });

  test('el registro deja cada anotación en una sola línea', () {
    expect(Registro.limpiar('a\nb\r\nc'), 'a b c');
  });
}
