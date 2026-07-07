ALTER SESSION SET NLS_DATE_FORMAT = 'DD/MM/YYYY';

-- se crea el paquete (la definición del pkg)
CREATE OR REPLACE PACKAGE pkg_gestion_morosidad IS

    -- Variable pública: valor de la multa por atraso, antes/después de descuento
    g_monto_multa    NUMBER(8);

    -- Variable pública: monto descontado por beneficio de tercera edad
    g_desc_terc_edad NUMBER(8);

    -- Función pública: recibe la edad del paciente a la fecha de la atención,
    -- retorna el porcentaje de descuento aplicado (0 si no corresponde) y
    -- descuenta ese monto de g_monto_multa.
    FUNCTION fn_aplica_descto_terc_edad(p_edad_paciente IN NUMBER) RETURN NUMBER;

END pkg_gestion_morosidad;
/

-- incluimos el cuerpo y lógica del paquete
CREATE OR REPLACE PACKAGE BODY pkg_gestion_morosidad IS

    FUNCTION fn_aplica_descto_terc_edad(p_edad_paciente IN NUMBER) RETURN NUMBER IS
        v_porc_descto PORC_DESCTO_3RA_EDAD.porcentaje_descto%TYPE := 0;
    BEGIN
        -- Estructura de control condicional: el beneficio sólo aplica a
        -- pacientes con más de 70 años a la fecha de la atención médica.
        IF p_edad_paciente > 70 THEN

            BEGIN
                -- Se busca el tramo de edad vigente en PORC_DESCTO_3RA_EDAD.
                -- Como los tramos se solapan en sus extremos (ej. 70 y 76),
                -- se ordena por anno_ini DESC y se toma el tramo más específico.
                SELECT porcentaje_descto
                  INTO v_porc_descto
                  FROM (SELECT porcentaje_descto
                          FROM PORC_DESCTO_3RA_EDAD
                         WHERE p_edad_paciente BETWEEN anno_ini AND anno_ter
                         ORDER BY anno_ini DESC)
                 WHERE ROWNUM = 1;
            EXCEPTION
                WHEN NO_DATA_FOUND THEN
                    -- No existe tramo definido para esa edad: no se aplica descuento
                    v_porc_descto := 0;
            END;

            -- Cálculo y aplicación del descuento sobre la multa vigente
            g_desc_terc_edad := ROUND(g_monto_multa * v_porc_descto / 100);
            g_monto_multa     := g_monto_multa - g_desc_terc_edad;
        ELSE
            -- No corresponde beneficio de tercera edad
            g_desc_terc_edad := 0;
        END IF;

        RETURN v_porc_descto;
    END fn_aplica_descto_terc_edad;

END pkg_gestion_morosidad;
/

-- se crea una función almacenada para obtener el nombre de la especialidad
-- a partir del identificador
CREATE OR REPLACE FUNCTION fn_obtiene_especialidad(
    p_esp_id IN ESPECIALIDAD.esp_id%TYPE
) RETURN VARCHAR2 IS
    v_nombre_especialidad ESPECIALIDAD.nombre%TYPE;
BEGIN
    SELECT nombre
      INTO v_nombre_especialidad
      FROM ESPECIALIDAD
     WHERE esp_id = p_esp_id;

    RETURN v_nombre_especialidad;
EXCEPTION
    WHEN NO_DATA_FOUND THEN
        RETURN 'SIN ESPECIALIDAD';
END fn_obtiene_especialidad;
/

-- crea el trigger para que se dispare en cada incersión en la tabla COMPROBANTE_MORA
CREATE OR REPLACE TRIGGER trg_comprobante_mora
    BEFORE INSERT ON comprobante_mora
    FOR EACH ROW
BEGIN
    -- Asigna el número de comprobante desde la secuencia
    :NEW.id_comprobante := seq_comprobante_mora.NEXTVAL;

    -- Si no se especifica fecha de emisión, se utiliza la fecha de ejecución
    IF :NEW.fecha_emision IS NULL THEN
        :NEW.fecha_emision := SYSDATE;
    END IF;
END trg_comprobante_mora;
/

-- se crea un procedimiento almacenado principal
CREATE OR REPLACE PROCEDURE pr_genera_pago_moroso(
    p_anno_acreditacion IN NUMBER
) IS

    -- VARRAY con el valor de la multa por día de atraso según especialidad.
    -- El índice se obtiene de esp_id / 100 (100->1, 200->2, ..., 900->9),
    -- respetando el orden de la Tabla 1 del enunciado.
    TYPE t_multas_especialidad IS VARRAY(9) OF NUMBER(6);
    v_multas_especialidad t_multas_especialidad :=
        t_multas_especialidad(1450, 1650, 1650, 2100, 2500, 1500, 2800, 2800, 3200);

    -- Multa general para especialidades no incluidas
    c_multa_dia_general  CONSTANT NUMBER(6) := 2600;

    v_anno_informar       NUMBER(4);
    v_edad_paciente       NUMBER(3);
    v_dias_morosidad      NUMBER(4);
    v_multa_dia           NUMBER(6);
    v_porc_descto         NUMBER(4);
    v_nombre_especialidad VARCHAR2(30);
    v_nombre_paciente     VARCHAR2(50);
    v_observacion         VARCHAR2(100);
    v_correlativo_error   NUMBER(10);
    v_mensaje_error       VARCHAR2(500);

    -- Cursor con las atenciones pagadas fuera de plazo durante el año a
    -- informar
    CURSOR cur_pagos_morosos(p_anno IN NUMBER) IS
        SELECT p.pac_run, p.dv_run, p.pnombre, p.apaterno, p.amaterno,
               p.fecha_nacimiento,
               a.ate_id, a.fecha_atencion, a.costo,
               m.esp_id,
               pa.fecha_venc_pago, pa.fecha_pago
          FROM pago_atencion pa
          JOIN atencion a ON a.ate_id = pa.ate_id
          JOIN paciente p ON p.pac_run = a.pac_run
          JOIN medico   m ON m.med_run = a.med_run
         WHERE EXTRACT(YEAR FROM pa.fecha_venc_pago) = p_anno
           AND pa.fecha_pago > pa.fecha_venc_pago  -- sólo pagos fuera de plazo
         -- ordenamos segun los solicitado
         ORDER BY pa.fecha_venc_pago ASC, p.apaterno ASC;

BEGIN
    -- El año a informar es siempre el anterior al de la reacreditación
    v_anno_informar := p_anno_acreditacion - 1;

    -- Las tablas de destino se truncan en tiempo de ejecución
    EXECUTE IMMEDIATE 'TRUNCATE TABLE PAGO_MOROSO';
    EXECUTE IMMEDIATE 'TRUNCATE TABLE COMPROBANTE_MORA';
    EXECUTE IMMEDIATE 'TRUNCATE TABLE PAGO_MOROSO_TOTALES';

    FOR reg_pago IN cur_pagos_morosos(v_anno_informar) LOOP

        -- Días de morosidad: diferencia entre fecha de pago real y fecha de vencimiento
        v_dias_morosidad := reg_pago.fecha_pago - reg_pago.fecha_venc_pago;

        -- Edad del paciente a la fecha en que se realizó la atención médica
        v_edad_paciente := FLOOR(
            MONTHS_BETWEEN(reg_pago.fecha_atencion, reg_pago.fecha_nacimiento) / 12
        );

        -- Nombre de la especialidad médica, vía Función Almacenada
        v_nombre_especialidad := fn_obtiene_especialidad(reg_pago.esp_id);

        -- Valor de la multa por día de atraso, obtenido desde el VARRAY
        BEGIN
            v_multa_dia := v_multas_especialidad(reg_pago.esp_id / 100);
        EXCEPTION
            WHEN SUBSCRIPT_OUTSIDE_LIMIT OR VALUE_ERROR THEN
                -- Especialidad no contemplada en la Tabla 1: aplica multa general
                v_multa_dia := c_multa_dia_general;
        END;

        -- Cálculo del monto de multa, almacenado en la variable pública del package
        pkg_gestion_morosidad.g_monto_multa := v_dias_morosidad * v_multa_dia;

        -- Se invoca el constructor público del package: calcula y descuenta
        -- el beneficio de tercera edad sobre g_monto_multa cuando corresponde
        v_porc_descto := pkg_gestion_morosidad.fn_aplica_descto_terc_edad(v_edad_paciente);

        -- Estructura de control condicional para la observación del registro:
        -- si no corresponde beneficio de tercera edad, la observación queda en NULL.
        IF pkg_gestion_morosidad.g_desc_terc_edad > 0 THEN
            v_observacion := 'Descuento tercera edad ' || v_porc_descto || '%';
        ELSE
            v_observacion := NULL;
        END IF;

        v_nombre_paciente := reg_pago.pnombre || ' ' || reg_pago.apaterno || ' ' || reg_pago.amaterno;

        -- Inserta el detalle de morosidad
        INSERT INTO PAGO_MOROSO (
            pac_run, pac_dv_run, pac_nombre, ate_id,
            fecha_venc_pago, fecha_pago, dias_morosidad,
            especialidad_atencion, costo_atencion, monto_multa, observacion
        ) VALUES (
            reg_pago.pac_run, reg_pago.dv_run, v_nombre_paciente, reg_pago.ate_id,
            reg_pago.fecha_venc_pago, reg_pago.fecha_pago, v_dias_morosidad,
            v_nombre_especialidad, reg_pago.costo,
            pkg_gestion_morosidad.g_monto_multa, v_observacion
        );

        -- Emite el comprobante de mora asociado; el trigger completa
        -- id_comprobante y fecha_emision (si no se informa).
        INSERT INTO comprobante_mora (
            ate_id, pac_run, dias_mora, multa_dia, monto_multa,
            descuento_pct, observacion
        ) VALUES (
            reg_pago.ate_id, reg_pago.pac_run, v_dias_morosidad, v_multa_dia,
            pkg_gestion_morosidad.g_monto_multa, v_porc_descto, v_observacion
        );

    END LOOP;

    -- Resumen de morosidad por especialidad: se listan TODAS las especialidades
    -- (tabla ESPECIALIDAD), aunque no tengan casos de morosidad registrados,
    -- dejando en 0 el total de multas y la cantidad de casos en ese escenario.
    INSERT INTO pago_moroso_totales (especialidad_atencion, total_multa, casos)
    SELECT e.nombre,
           NVL(SUM(pm.monto_multa), 0),
           NVL(COUNT(pm.ate_id), 0)
      FROM ESPECIALIDAD e
      LEFT JOIN PAGO_MOROSO pm ON pm.especialidad_atencion = e.nombre
     GROUP BY e.nombre;

    COMMIT;

EXCEPTION
    WHEN OTHERS THEN
        ROLLBACK;
        v_mensaje_error := SQLERRM;

        SELECT NVL(MAX(nro_correlativo), 0) + 1
          INTO v_correlativo_error
          FROM ERRORES_PROCESO;

        INSERT INTO ERRORES_PROCESO (nro_correlativo, subprograma_error, descripcion_error)
        VALUES (v_correlativo_error, 'PR_GENERA_PAGO_MOROSO', v_mensaje_error);

        COMMIT;
END pr_genera_pago_moroso;
/

-- variable bind para al año de acreditación
VARIABLE bind_anno_acreditacion NUMBER

BEGIN
    -- Por defecto, año de reacreditación = año actual de ejecución.
    :bind_anno_acreditacion := EXTRACT(YEAR FROM SYSDATE);
END;
/

-- ejecuta el proceso
EXEC pr_genera_pago_moroso(:bind_anno_acreditacion);

-- verificación del proceso ejecutado
SELECT * FROM PAGO_MOROSO ORDER BY fecha_venc_pago;
SELECT * FROM COMPROBANTE_MORA ORDER BY id_comprobante;
SELECT * FROM pago_moroso_totales ORDER BY especialidad_atencion;
SELECT * FROM ERRORES_PROCESO ORDER BY nro_correlativo;