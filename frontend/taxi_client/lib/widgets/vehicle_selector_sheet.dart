import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import 'ui/glass_sheet.dart';
import 'ui/pill_button.dart';
import 'ui/scrollable_address.dart';

/// Muestra centimos solo cuando el precio los tiene (805.31) y enteros cuando
/// no (805). Redondear siempre a 0 decimales escondia el 10 % de descuento:
/// 805.31 y 724.78 se pintaban como 805 y 725.
String _formatoPrecio(double valor) {
  if ((valor - valor.roundToDouble()).abs() < 0.005) {
    return valor.toStringAsFixed(0);
  }
  return valor.toStringAsFixed(2);
}

/// Modelo de vehículo con su precio y datos
class VehicleOption {
  final String type;
  final double price;

  /// Precio cuando se paga por TRANSFERENCIA externa: ya incluye el recargo
  /// (10% por defecto), calculado por el backend.
  final double priceTransferencia;

  /// Precio sin el descuento del primer viaje. Si no hay descuento vale lo
  /// mismo que [price].
  final double precioOriginal;

  /// True cuando el backend aplico el 10 % automatico de cliente nuevo.
  final bool descuentoAplicado;

  /// True cuando el descuento aplicado es el 10 % del programa de referidos.
  final bool descuentoReferidoAplicado;

  /// Monto descontado (precio original - precio final).
  final double descuentoPrimerViaje;

  /// Monto del descuento por promocion del panel (no acumulable).
  final double descuentoPromocion;

  /// Monto del descuento por referido (no acumulable).
  final double descuentoReferido;

  /// Tipo del descuento aplicado, tal como lo manda el backend:
  /// 'primer_viaje', 'referido', 'promocion' o 'ninguno'.
  final String tipoDescuento;

  /// Porcentaje del descuento (0.10 = 10 %).
  final double descuentoPorcentaje;

  /// True si el backend aplico la campana promocional a esta cotizacion.
  final bool campanaPromocional;

  /// Saldo de la bolsa promocional que se descontara del precio total.
  final double saldoPromocionalUsado;

  /// Saldo de la bolsa promocional si se paga por Transferencia.
  ///
  /// El recargo del 10 % se aplica al precio base ANTES de usar el saldo, asi
  /// que la bolsa tambien puede cubrir parte del recargo y este monto puede
  /// ser mayor que [saldoPromocionalUsado].
  final double saldoPromocionalUsadoTransferencia;

  /// Lo que queda por pagar despues de la bolsa promocional, en efectivo o
  /// con billetera (sin el recargo por transferencia).
  final double montoRestante;

  /// Lo que queda por pagar si se elige Transferencia: el precio con recargo
  /// menos la bolsa promocional aplicada a ese precio.
  final double montoRestanteTransferencia;

  /// Bono que recibira el chofer si se cierra el viaje con la campana.
  final double bonoChoferCampana;

  final String iconPath;
  final String displayName;

  VehicleOption({
    required this.type,
    required this.price,
    required this.iconPath,
    required this.displayName,
    double? priceTransferencia,
    double? precioOriginal,
    bool? descuentoAplicado,
    bool? descuentoReferidoAplicado,
    double? descuentoPrimerViaje,
    double? descuentoPromocion,
    double? descuentoReferido,
    String? tipoDescuento,
    double? descuentoPorcentaje,
    bool? campanaPromocional,
    double? saldoPromocionalUsado,
    double? saldoPromocionalUsadoTransferencia,
    double? montoRestante,
    double? montoRestanteTransferencia,
    double? bonoChoferCampana,
  })  : priceTransferencia = priceTransferencia ?? price * 1.10,
        precioOriginal = precioOriginal ?? price,
        descuentoAplicado = descuentoAplicado ?? false,
        descuentoReferidoAplicado = descuentoReferidoAplicado ?? false,
        descuentoPrimerViaje = descuentoPrimerViaje ?? 0,
        descuentoPromocion = descuentoPromocion ?? 0,
        descuentoReferido = descuentoReferido ?? 0,
        tipoDescuento = tipoDescuento ?? 'ninguno',
        descuentoPorcentaje = descuentoPorcentaje ?? 0,
        campanaPromocional = campanaPromocional ?? false,
        saldoPromocionalUsado = saldoPromocionalUsado ?? 0,
        saldoPromocionalUsadoTransferencia =
            saldoPromocionalUsadoTransferencia ?? saldoPromocionalUsado ?? 0,
        montoRestante = montoRestante ?? price,
        montoRestanteTransferencia =
            montoRestanteTransferencia ?? (priceTransferencia ?? price * 1.10),
        bonoChoferCampana = bonoChoferCampana ?? 0;

  /// Precio final segun el metodo de pago elegido.
  double priceFor(String metodo) =>
      metodo == 'Transferencia' ? priceTransferencia : price;

  /// Excedente que paga el cliente despues de la bolsa promocional. Es lo
  /// que se le cobra en mano (Efectivo), por fuera (Transferencia) o se le
  /// debita del Fondo real (Billetera).
  double montoRestanteFor(String metodo) =>
      metodo == 'Transferencia'
          ? montoRestanteTransferencia
          : montoRestante;

  /// Saldo promocional que cubre el precio final del metodo elegido.
  double saldoPromocionalUsadoFor(String metodo) =>
      metodo == 'Transferencia'
          ? saldoPromocionalUsadoTransferencia
          : saldoPromocionalUsado;

  /// Monto del descuento comercial (referido, primer viaje o promocion) que
  /// ya viene restado en [price], escalado al metodo elegido.
  double descuentoFor(String metodo) {
    final descuento = priceOriginalFor(metodo) - priceFor(metodo);
    return descuento > 0 ? descuento : 0;
  }

  /// Etiqueta del descuento que se pinta en el desglose, segun SU tipo real.
  String get etiquetaDescuento {
    switch (tipoDescuento) {
      case 'referido':
        return 'Descuento por referido';
      case 'promocion':
        return 'Descuento por promoción';
      case 'primer_viaje':
        return 'Descuento 1er viaje';
      case 'bono_cliente':
        return 'Descuento por bonificación';
    }
    // Respaldo si el backend no manda `tipo_descuento` (app vieja).
    if (descuentoReferidoAplicado || descuentoReferido > 0) {
      return 'Descuento por referido';
    }
    if (descuentoPrimerViaje > 0) return 'Descuento 1er viaje';
    if (descuentoPromocion > 0) return 'Descuento por promoción';
    return 'Descuento';
  }

  /// True si hay bolsa promocional aplicada en esta cotizacion (para
  /// cualquiera de los metodos).
  bool get tieneCampana =>
      campanaPromocional &&
      (saldoPromocionalUsado > 0 || saldoPromocionalUsadoTransferencia > 0);

  /// Precio original (tachado) para el metodo de pago elegido. En
  /// transferencia se le aplica el mismo recargo que al precio final para que
  /// la comparacion sea justa.
  double priceOriginalFor(String metodo) {
    if (!descuentoAplicado || precioOriginal <= price) return priceFor(metodo);
    if (metodo == 'Transferencia' && price > 0) {
      return precioOriginal * (priceTransferencia / price);
    }
    return precioOriginal;
  }

  /// Texto del badge del descuento, segun el tipo que aplico el backend:
  /// "¡10% Dcto. por Promoción aplicado!", "¡10% Dcto. por Referido
  /// aplicado!" o "¡10% Dcto. 1er Viaje!".
  String get badgeDescuento {
    final pct = (descuentoPorcentaje * 100).round();
    final sufijo = pct > 0 ? '$pct% ' : '';
    final esPromo = tipoDescuento == 'promocion' ||
        (tipoDescuento == 'ninguno' && descuentoPromocion > 0);
    final esReferido = tipoDescuento == 'referido' ||
        (tipoDescuento == 'ninguno' && descuentoReferido > 0);
    if (tipoDescuento == 'bono_cliente') {
      return '¡${sufijo}Dcto. por bonificación aplicado!';
    }
    if (esPromo) {
      return '¡${sufijo}Dcto. por Promoción aplicado!';
    }
    if (esReferido) {
      return '¡${sufijo}Dcto. por Referido aplicado!';
    }
    return '¡${sufijo}Dcto. 1er Viaje!';
  }

  factory VehicleOption.fromApi(Map<String, dynamic> json) {
    final type = json['vehicle_type'] as String;
    String iconPath;
    String displayName;
    
    switch (type) {
      case 'moto':
        iconPath = 'assets/icons/moto_scooter.png';
        displayName = 'Moto';
        break;
      case 'triciclo':
        iconPath = 'assets/icons/triciclo_rickshaw.png';
        displayName = 'Triciclo';
        break;
      case 'basico':
        iconPath = 'assets/icons/basico_lada.png';
        displayName = 'Básico';
        break;
      case 'confort':
        iconPath = 'assets/icons/confort_suv.png';
        displayName = 'Confort';
        break;
      default:
        iconPath = 'assets/icons/basico_lada.png';
        displayName = type;
    }
    
    final precio = (json['price'] as num).toDouble();
    return VehicleOption(
      type: type,
      price: precio,
      priceTransferencia: (json['price_transferencia'] as num?)?.toDouble() ??
          precio * 1.10,
      precioOriginal: (json['precio_original'] as num?)?.toDouble() ?? precio,
      descuentoAplicado: json['descuento_aplicado'] == true,
      descuentoReferidoAplicado:
          json['descuento_referido_aplicado'] == true,
      descuentoPrimerViaje:
          (json['descuento_primer_viaje'] as num?)?.toDouble() ?? 0,
      descuentoPromocion:
          (json['descuento_cliente'] as num?)?.toDouble() ?? 0,
      descuentoReferido:
          (json['descuento_referido'] as num?)?.toDouble() ?? 0,
      tipoDescuento: (json['tipo_descuento'] as String?) ?? 'ninguno',
      descuentoPorcentaje:
          (json['descuento_porcentaje'] as num?)?.toDouble() ?? 0,
      campanaPromocional: json['campana_promocional'] == true,
      saldoPromocionalUsado:
          (json['saldo_promocional_usado'] as num?)?.toDouble() ?? 0,
      saldoPromocionalUsadoTransferencia:
          (json['saldo_promocional_usado_transferencia'] as num?)?.toDouble(),
      montoRestante: (json['monto_restante'] as num?)?.toDouble() ?? precio,
      montoRestanteTransferencia:
          (json['monto_restante_transferencia'] as num?)?.toDouble() ??
              ((json['price_transferencia'] as num?)?.toDouble() ??
                  precio * 1.10),
      bonoChoferCampana:
          (json['bono_chofer_campana'] as num?)?.toDouble() ?? 0,
      iconPath: iconPath,
      displayName: displayName,
    );
  }
}

/// BottomSheet de selección de vehículo (Paso 2 del flujo).
///
/// Recibe `selectedIndex` y `onVehicleSelected(int)`. La reconstrucción se
/// controla desde fuera con `StatefulBuilder` para que al tocar una tarjeta
/// solo cambie el resaltado y el precio, sin cerrar/reabrir el sheet.
class VehicleSelectorSheet extends StatelessWidget {
  final String pickupAddress;
  final String dropoffAddress;
  final double distanceKm;

  /// Duracion del trayecto en minutos (la de OSRM, no la llegada del chofer).
  final double durationMin;
  final String etaText;
  final String paymentMethod;

  /// Saldo actual de la billetera del pasajero (Fondo). Se muestra en el
  /// selector y bloquea el viaje si no alcanza.
  final double walletBalance;

  /// Campana "Sabado de RapiTaxi": saldo promocional vigente del cliente.
  final double promoBalance;

  /// True si la campana promocional sigue vigente.
  final bool promoActive;

  /// Recargo configurado para pago por transferencia (0.10 = 10%).
  final double transferSurchargeRate;

  /// Cambia el metodo de pago elegido (Efectivo / Billetera / Transferencia).
  final ValueChanged<String> onPaymentMethodChanged;

  final List<VehicleOption> vehicles;
  final int selectedIndex;
  final int numPasajes;
  final bool equipaje;
  final bool mascota;
  final ValueChanged<int> onPasajerosChanged;
  final ValueChanged<bool> onEquipajeChanged;
  final ValueChanged<bool> onMascotaChanged;
  final ValueChanged<int> onVehicleSelected;
  final VoidCallback onConfirmTrip;
  final VoidCallback? onBack;
  final bool isLoading;

  const VehicleSelectorSheet({
    super.key,
    required this.pickupAddress,
    required this.dropoffAddress,
    required this.distanceKm,
    this.durationMin = 0,
    required this.etaText,
    required this.paymentMethod,
    required this.onPaymentMethodChanged,
    this.walletBalance = 0,
    this.promoBalance = 0,
    this.promoActive = false,
    this.transferSurchargeRate = 0.10,
    required this.vehicles,
    required this.selectedIndex,
    required this.numPasajes,
    required this.equipaje,
    required this.mascota,
    required this.onPasajerosChanged,
    required this.onEquipajeChanged,
    required this.onMascotaChanged,
    required this.onVehicleSelected,
    required this.onConfirmTrip,
    this.onBack,
    this.isLoading = false,
  });

  VehicleOption get _selected => vehicles[selectedIndex];

  /// La billetera solo confirma si el saldo real (Fondo) cubre el EXCEDENTE
  /// que queda despues de la bolsa promocional. Con efectivo o transferencia
  /// externa no hay nada que validar aqui.
  bool get _puedeConfirmar =>
      paymentMethod != 'Billetera' ||
      walletBalance + 0.009 >= _selected.montoRestanteFor('Billetera');

  /// Fila del desglose de campana: etiqueta a la izquierda y monto a la
  /// derecha. Los montos negativos se pintan con su signo (saldo promocional).
  Widget _filaDesglose(
    String etiqueta,
    double monto, {
    required Color color,
    bool destacado = false,
  }) {
    final texto = monto < 0
        ? '-${_formatoPrecio(monto.abs())} CUP'
        : '${_formatoPrecio(monto)} CUP';
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Flexible(
          child: Text(
            etiqueta,
            style: TextStyle(
              fontSize: destacado ? 13 : 12,
              fontWeight: destacado ? FontWeight.w700 : FontWeight.w600,
              color: AppColors.tinta,
            ),
          ),
        ),
        const SizedBox(width: 8),
        Text(
          texto,
          style: TextStyle(
            fontSize: destacado ? 15 : 12,
            fontWeight: destacado ? FontWeight.w800 : FontWeight.w600,
            color: color,
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return GlassSheet(
      showHandle: false,
      padding: EdgeInsets.zero,
      // La hoja nunca debe pasar del alto util de la pantalla. El contenido
      // (direcciones, vehiculos, pago y desglose) se desplaza dentro de un
      // `Flexible`, y el boton de confirmar queda SIEMPRE visible abajo: el
      // aviso del 10 % de Transferencia y el desglose de la campana agregan
      // alto y antes empujaban el boton fuera de la pantalla.
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.92,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: SingleChildScrollView(
                physics: const ClampingScrollPhysics(),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const SizedBox(height: 10),
                    // Cabecera: botón "Cambiar ruta" + indicador de arrastre
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          if (onBack != null)
                            InkWell(
                              onTap: onBack,
                              borderRadius: BorderRadius.circular(20),
                              child: Padding(
                                padding: const EdgeInsets.all(6),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const Icon(Icons.arrow_back, size: 18),
                                    const SizedBox(width: 4),
                                    Text(
                                      'Cambiar ruta',
                                      style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w600,
                                        color: Colors.grey[700],
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            )
                          else
                            const SizedBox(width: 80),
                          Container(
                            width: 40,
                            height: 4,
                            decoration: BoxDecoration(
                              color: const Color(0xFFD2D6DB),
                              borderRadius: BorderRadius.circular(2),
                            ),
                          ),
                          const SizedBox(width: 80),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 20),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _AddressRow(
                            icon: Icons.circle,
                            iconColor: Colors.green,
                            address: pickupAddress,
                            label: 'Recogida',
                          ),
                          const SizedBox(height: 8),
                          _AddressRow(
                            icon: Icons.flag,
                            iconColor: const Color(0xFFB91C1C),
                            address: dropoffAddress,
                            label: 'Destino',
                          ),
                          // Distancia y tiempo REALES del trazado (OSRM). Si la ruta
                          // aun no tiene datos no se muestra nada en vez de un "0.0 km"
                          // que parezca un fallo.
                          if (distanceKm > 0) ...[
                            const SizedBox(height: 8),
                            Row(
                              children: [
                                const Icon(Icons.route_rounded,
                                    size: 15, color: AppColors.secundario),
                                const SizedBox(width: 6),
                                Text(
                                  '${distanceKm.toStringAsFixed(1)} km · '
                                  '${durationMin.ceil()} min',
                                  style: const TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: AppColors.secundario,
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    SizedBox(
                      height: 110,
                      child: ListView.builder(
                        scrollDirection: Axis.horizontal,
                        physics: const BouncingScrollPhysics(),
                        padding: const EdgeInsets.symmetric(horizontal: 20),
                        itemCount: vehicles.length,
                        itemBuilder: (context, index) {
                          final isSelected = index == selectedIndex;
                          return _VehicleCard(
                            vehicle: vehicles[index],
                            isSelected: isSelected,
                            onTap: () => onVehicleSelected(index),
                          );
                        },
                      ),
                    ),
                    const SizedBox(height: 16),
                    // Pasajeros / equipaje / mascota: se envian con la solicitud y el
                    // chofer los ve antes de aceptar.
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 20),
                      child: Column(
                        children: [
                          Row(
                            children: [
                              const Icon(Icons.people_alt_rounded,
                                  size: 18, color: AppColors.secundario),
                              const SizedBox(width: 8),
                              const Text(
                                'Pasajeros',
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                  color: AppColors.tinta,
                                ),
                              ),
                              const Spacer(),
                              _PassengerCounter(
                                value: numPasajes,
                                onChanged: onPasajerosChanged,
                              ),
                            ],
                          ),
                          const SizedBox(height: 10),
                          Row(
                            children: [
                              Expanded(
                                child: _ExtraToggle(
                                  icon: Icons.luggage_rounded,
                                  label: 'Equipaje',
                                  value: equipaje,
                                  onChanged: onEquipajeChanged,
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: _ExtraToggle(
                                  icon: Icons.pets_rounded,
                                  label: 'Mascota',
                                  value: mascota,
                                  onChanged: onMascotaChanged,
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 14),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 20),
                      child: _PaymentSelector(
                        value: paymentMethod,
                        walletBalance: walletBalance,
                        transferSurchargeRate: transferSurchargeRate,
                        montoRestanteBilletera:
                            _selected.montoRestanteFor('Billetera'),
                        montoRestanteTransferencia:
                            _selected.montoRestanteFor('Transferencia'),
                        onChanged: onPaymentMethodChanged,
                      ),
                    ),
                    const SizedBox(height: 14),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 20),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Expanded(
                            child: Column(
                              children: [
                                Icon(Icons.attach_money,
                                    size: 20, color: Colors.grey[600]),
                                const SizedBox(height: 4),
                                Text(
                                  'Precio',
                                  style: TextStyle(
                                      fontSize: 10, color: Colors.grey[600]),
                                ),
                                const SizedBox(height: 2),
                                if (_selected.descuentoAplicado)
                                  Text(
                                    '${_formatoPrecio(_selected.priceOriginalFor(paymentMethod))} CUP',
                                    maxLines: 1,
                                    style: const TextStyle(
                                      fontSize: 11,
                                      color: AppColors.secundario,
                                      decoration: TextDecoration.lineThrough,
                                      decorationColor: AppColors.secundario,
                                    ),
                                  ),
                                Text(
                                  '${_formatoPrecio(_selected.priceFor(paymentMethod))} CUP',
                                  maxLines: 1,
                                  style: TextStyle(
                                    fontSize: _selected.descuentoAplicado ? 18 : 14,
                                    fontWeight: FontWeight.bold,
                                    color: _selected.descuentoAplicado
                                        ? AppColors.exito
                                        : AppColors.ambar,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          _DetailColumn(
                            icon: Icons.payment,
                            label: 'Pago',
                            value: paymentMethod,
                          ),
                          _DetailColumn(
                            icon: Icons.access_time,
                            label: 'Llegada',
                            value: etaText,
                          ),
                        ],
                      ),
                    ),
                    if (_selected.tieneCampana ||
                        _selected.descuentoAplicado) ...[
                      const SizedBox(height: 10),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 20),
                        child: Container(
                          width: double.infinity,
                          padding:
                              const EdgeInsets.symmetric(vertical: 10, horizontal: 12),
                          decoration: BoxDecoration(
                            color: AppColors.secundario.withValues(alpha: 0.10),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: AppColors.secundario.withValues(alpha: 0.35),
                            ),
                          ),
                          child: Column(
                            children: [
                              // Subtotal: precio con el recargo de
                              // Transferencia ya aplicado y SIN los descuentos
                              // comerciales ni la bolsa promocional.
                              _filaDesglose(
                                'Subtotal',
                                _selected.priceOriginalFor(paymentMethod),
                                color: AppColors.tinta,
                              ),
                              if (_selected.descuentoFor(paymentMethod) > 0) ...[
                                const SizedBox(height: 4),
                                _filaDesglose(
                                  _selected.etiquetaDescuento,
                                  -_selected.descuentoFor(paymentMethod),
                                  color: AppColors.exito,
                                ),
                              ],
                              if (_selected
                                      .saldoPromocionalUsadoFor(paymentMethod) >
                                  0) ...[
                                const SizedBox(height: 4),
                                _filaDesglose(
                                  'Saldo Promocional',
                                  -_selected
                                      .saldoPromocionalUsadoFor(paymentMethod),
                                  color: AppColors.exito,
                                ),
                              ],
                              const Divider(height: 12),
                              _filaDesglose(
                                paymentMethod == 'Transferencia'
                                    ? 'A pagar por Transferencia'
                                    : paymentMethod == 'Billetera'
                                        ? 'A pagar con Billetera'
                                        : 'A pagar en Efectivo',
                                _selected.montoRestanteFor(paymentMethod),
                                color: AppColors.ambar,
                                destacado: true,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                    if (_selected.descuentoAplicado) ...[
                      const SizedBox(height: 10),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 20),
                        child: Container(
                          width: double.infinity,
                          padding:
                              const EdgeInsets.symmetric(vertical: 8, horizontal: 12),
                          decoration: BoxDecoration(
                            color: AppColors.exito.withValues(alpha: 0.10),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: AppColors.exito.withValues(alpha: 0.35),
                            ),
                          ),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              const Icon(Icons.local_offer_rounded,
                                  size: 16, color: AppColors.exito),
                              const SizedBox(width: 6),
                              Flexible(
                                child: Text(
                                  _selected.badgeDescuento,
                                  textAlign: TextAlign.center,
                                  style: const TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w700,
                                    color: AppColors.exito,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                    const SizedBox(height: 16),
                  ],
                ),
              ),
            ),
            // El boton vive FUERA del scroll: queda fijo al pie de la hoja y
            // se ve aunque Transferencia agregue el aviso del recargo o la
            // campana sume el desglose de tres lineas.
            Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(20, 10, 20, 24),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.94),
                border: Border(
                  top: BorderSide(
                    color: const Color(0xFFE5E7EB).withValues(alpha: 0.9),
                  ),
                ),
              ),
              child: PillButton(
                label: isLoading ? 'Solicitando...' : 'Viajar ahora',
                loading: isLoading,
                loadingLabel: 'Solicitando...',
                icon: Icons.local_taxi_rounded,
                onPressed:
                    isLoading || !_puedeConfirmar ? null : onConfirmTrip,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Contador compacto de pasajeros (1 a 6).
class _PassengerCounter extends StatelessWidget {
  final int value;
  final ValueChanged<int> onChanged;

  const _PassengerCounter({
    required this.value,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
      decoration: BoxDecoration(
        color: AppColors.campo,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppColors.borde),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _stepButton(
            icon: Icons.remove_rounded,
            enabled: value > 1,
            onTap: () => onChanged(value - 1),
            tooltip: 'Quitar pasajero',
          ),
          SizedBox(
            width: 26,
            child: Text(
              '$value',
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w700,
                color: AppColors.tinta,
              ),
            ),
          ),
          _stepButton(
            icon: Icons.add_rounded,
            enabled: value < 6,
            onTap: () => onChanged(value + 1),
            tooltip: 'Agregar pasajero',
          ),
        ],
      ),
    );
  }

  Widget _stepButton({
    required IconData icon,
    required bool enabled,
    required VoidCallback onTap,
    required String tooltip,
  }) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: enabled ? onTap : null,
        borderRadius: BorderRadius.circular(9),
        child: Container(
          width: 26,
          height: 26,
          decoration: BoxDecoration(
            color: enabled ? Colors.white : Colors.transparent,
            borderRadius: BorderRadius.circular(9),
            border: Border.all(
              color: enabled ? AppColors.borde : Colors.transparent,
            ),
          ),
          child: Icon(
            icon,
            size: 16,
            color: enabled ? AppColors.tinta : AppColors.deshabilitadoTexto,
          ),
        ),
      ),
    );
  }
}

/// Chip de equipaje/mascota: se enciende con el acento del tema.
class _ExtraToggle extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool value;
  final ValueChanged<bool> onChanged;

  const _ExtraToggle({
    required this.icon,
    required this.label,
    required this.value,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: () => onChanged(!value),
      borderRadius: BorderRadius.circular(12),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: value ? AppColors.acentoSuave : AppColors.campo,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: value ? AppColors.acento : AppColors.borde,
            width: value ? 1.5 : 1,
          ),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              icon,
              size: 16,
              color: value ? AppColors.acento : AppColors.secundario,
            ),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: value ? FontWeight.w700 : FontWeight.w500,
                  color: value ? AppColors.tinta : AppColors.secundario,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _AddressRow extends StatelessWidget {
  final IconData icon;
  final Color iconColor;
  final String address;
  final String label;

  const _AddressRow({
    required this.icon,
    required this.iconColor,
    required this.address,
    required this.label,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Icon(icon, size: 10, color: iconColor),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                label,
                style: TextStyle(
                  fontSize: 10,
                  color: Colors.grey[600],
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 2),
              ScrollableAddress(
                address,
                style: const TextStyle(
                  fontSize: 13,
                  color: Color(0xFF1F2937),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _VehicleCard extends StatelessWidget {
  final VehicleOption vehicle;
  final bool isSelected;
  final VoidCallback onTap;

  const _VehicleCard({
    required this.vehicle,
    required this.isSelected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        width: 100,
        margin: const EdgeInsets.only(right: 12),
        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 8),
        decoration: BoxDecoration(
          color: isSelected ? AppColors.acentoSuave : AppColors.campo,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: isSelected ? AppColors.acento : AppColors.borde,
            width: isSelected ? 2 : 1,
          ),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Expanded(
              child: Center(
                child: Image.asset(
                  vehicle.iconPath,
                  cacheWidth: 256,
                  fit: BoxFit.contain,
                  errorBuilder: (context, error, stack) =>
                      const Icon(Icons.directions_car, size: 48),
                ),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              vehicle.displayName,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12,
                fontWeight: isSelected ? FontWeight.w700 : FontWeight.w500,
                color: isSelected ? AppColors.tinta : AppColors.secundario,
                decoration: isSelected ? TextDecoration.underline : null,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ],
        ),
      ),
    );
  }
}

/// Selector de metodo de pago con las tres opciones reales del backend:
/// Efectivo, Billetera (saldo) y Transferencia externa (con recargo).
///
/// * Billetera muestra el saldo y avisa si no alcanza.
/// * Transferencia muestra el aviso del recargo configurado y el precio ya
///   incluye ese porcentaje (lo calculo el backend).
class _PaymentSelector extends StatelessWidget {
  final String value;
  final double walletBalance;
  final double transferSurchargeRate;

  /// Excedente que se debita del Fondo real al pagar con Billetera (ya
  /// descontada la bolsa promocional).
  final double montoRestanteBilletera;

  /// Excedente por transferencia (incluye el recargo y ya descuenta la bolsa
  /// promocional).
  final double montoRestanteTransferencia;
  final ValueChanged<String> onChanged;

  const _PaymentSelector({
    required this.value,
    required this.walletBalance,
    required this.transferSurchargeRate,
    required this.montoRestanteBilletera,
    required this.montoRestanteTransferencia,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final sinSaldo = walletBalance + 0.009 < montoRestanteBilletera;
    final porcentaje = (transferSurchargeRate * 100).toStringAsFixed(
        transferSurchargeRate * 100 == (transferSurchargeRate * 100).round()
            ? 0
            : 1);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Icon(Icons.account_balance_wallet_outlined,
                size: 18, color: AppColors.secundario),
            const SizedBox(width: 8),
            const Text(
              'Método de pago',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: AppColors.tinta,
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: _MetodoCard(
                icon: Icons.payments_outlined,
                label: 'Efectivo',
                selected: value == 'Efectivo',
                onTap: () => onChanged('Efectivo'),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: _MetodoCard(
                icon: Icons.account_balance_wallet_outlined,
                label: 'Billetera',
                detalle: '${walletBalance.toStringAsFixed(0)} CUP',
                selected: value == 'Billetera',
                onTap: () => onChanged('Billetera'),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: _MetodoCard(
                icon: Icons.swap_horiz_rounded,
                label: 'Transferencia',
                selected: value == 'Transferencia',
                onTap: () => onChanged('Transferencia'),
              ),
            ),
          ],
        ),
        if (value == 'Billetera' && sinSaldo) ...[
          const SizedBox(height: 8),
          _Aviso(
            icon: Icons.error_outline,
            color: AppColors.error,
            texto: 'Saldo insuficiente: tienes '
                '${walletBalance.toStringAsFixed(2)} CUP y necesitas '
                '${montoRestanteBilletera.toStringAsFixed(2)} CUP para el '
                'excedente del viaje. Elige otro método de pago.',
          ),
        ],
        if (value == 'Transferencia') ...[
          const SizedBox(height: 8),
          _Aviso(
            icon: Icons.info_outline,
            color: AppColors.ambar,
            texto: 'Al pagar por transferencia, se añade un $porcentaje% al '
                'costo del viaje. Te queda por transferir '
                '${montoRestanteTransferencia.toStringAsFixed(2)} CUP.',
          ),
        ],
      ],
    );
  }
}

class _MetodoCard extends StatelessWidget {
  final IconData icon;
  final String label;
  final String? detalle;
  final bool selected;
  final VoidCallback onTap;

  const _MetodoCard({
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
    this.detalle,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
        decoration: BoxDecoration(
          color: selected ? AppColors.acentoSuave : AppColors.campo,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: selected ? AppColors.acento : AppColors.borde,
            width: selected ? 1.5 : 1,
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon,
                size: 18,
                color: selected ? AppColors.tinta : AppColors.secundario),
            const SizedBox(height: 4),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                color: selected ? AppColors.tinta : AppColors.secundario,
              ),
            ),
            if (detalle != null) ...[
              const SizedBox(height: 1),
              Text(
                detalle!,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                    fontSize: 10, color: AppColors.secundario),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _Aviso extends StatelessWidget {
  final IconData icon;
  final Color color;
  final String texto;

  const _Aviso({
    required this.icon,
    required this.color,
    required this.texto,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 15, color: color),
          const SizedBox(width: 7),
          Expanded(
            child: Text(
              texto,
              style: TextStyle(fontSize: 11.5, color: color, height: 1.3),
            ),
          ),
        ],
      ),
    );
  }
}

class _DetailColumn extends StatelessWidget {
  final IconData icon;
  final String label;
  final String value;

  const _DetailColumn({
    required this.icon,
    required this.label,
    required this.value,
  });

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: Column(
        children: [
          Icon(icon, size: 20, color: Colors.grey[600]),
          const SizedBox(height: 4),
          Text(
            label,
            style: TextStyle(fontSize: 10, color: Colors.grey[600]),
          ),
          const SizedBox(height: 2),
          Text(
            value,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.bold,
              color: Colors.grey[900],
            ),
            maxLines: 1,
          ),
        ],
      ),
    );
  }
}
