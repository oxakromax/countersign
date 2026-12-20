import 'models.dart';
import 'pairing.dart';

/// Órdenes puntuales que entiende `csign agente`. Cada una abre su propia
/// conexión al socket Unix.
abstract interface class AgentApi {
  Future<AgentStatus> status();

  Future<void> unlock(String pin);

  Future<void> lock();

  Future<void> forget();

  Future<void> vaultCreate(String pin);

  Future<List<VaultEntry>> vaultList();

  Future<void> vaultAdd({
    required String name,
    required String type,
    required String value,
  });

  Future<void> vaultRemove(List<String> names);

  /// Vuelve a mandar esas entradas al celular.
  Future<void> vaultSend(List<String> names);

  /// Sincroniza con el celular. Con [auto] el agente no repite una reciente.
  Future<void> sync({bool auto = false});

  Future<void> guiDecide({
    required String id,
    required bool approved,
    required List<String> values,
  });

  /// Empieza a emparejar un celular. A diferencia de las demás órdenes, su
  /// conexión queda abierta hasta que termina o se cancela.
  Future<PairingConnection> pair();
}
