-- Declaración de variables BIND (ingreso paramétrico al bloque PL/SQL)
VARIABLE b_periodo VARCHAR2(6);
VARIABLE b_limite NUMBER;

EXEC :b_periodo := '062021';
EXEC :b_limite := 250000;

DECLARE
    -- Definición de VARRAY para almacenar los porcentajes de asignación de movilización extra
    TYPE t_varray_movilizacion IS VARRAY(5) OF NUMBER(3,1);
    v_porc_movilizacion t_varray_movilizacion := t_varray_movilizacion(2, 4, 5, 7, 9);
    
    -- Excepción definida por el usuario para el límite de asignación
    ex_limite_excedido EXCEPTION;
    
    -- Definición de registro para almacenar los datos que irán a la tabla de detalle
    v_reg_detalle detalle_asignacion_mes%ROWTYPE;

    -- Variables locales para cálculos en el ciclo
    v_nro_asesorias      NUMBER(3);
    v_total_honorarios   NUMBER(10);
    v_nom_comuna         comuna.nom_comuna%TYPE;
    v_porc_contrato      tipo_contrato.incentivo%TYPE;
    v_porc_profesion     porcentaje_profesion.asignacion%TYPE;
    
    v_asig_movilizacion  NUMBER(10);
    v_asig_contrato      NUMBER(10);
    v_asig_profesion     NUMBER(10);
    v_total_asignaciones NUMBER(10);
    
    -- Cursor explícito sin parámetros: obtiene los datos básicos de los profesionales
    -- Se integra un JOIN a PROFESION para poder cumplir con el ordenamiento solicitado:
    -- "en forma ascendente por profesión, apellido paterno y nombre"
    CURSOR cur_profesionales IS
        SELECT p.numrun_prof,
               p.dvrun_prof,
               p.nombre,
               p.appaterno,
               p.apmaterno,
               p.cod_comuna,
               p.cod_profesion,
               p.cod_tpcontrato,
               p.sueldo,
               pr.nombre_profesion
        FROM profesional p
        JOIN profesion pr ON p.cod_profesion = pr.cod_profesion
        ORDER BY pr.nombre_profesion ASC, p.appaterno ASC, p.nombre ASC;

BEGIN
    -- Limpieza del entorno de trabajo (truncado de tablas en tiempo de ejecución)
    EXECUTE IMMEDIATE 'TRUNCATE TABLE detalle_asignacion_mes';
    EXECUTE IMMEDIATE 'TRUNCATE TABLE resumen_mes_profesion';
    EXECUTE IMMEDIATE 'TRUNCATE TABLE errores_proceso';
    
    -- Eliminación y creación de la secuencia de errores en tiempo de ejecución
    BEGIN
        EXECUTE IMMEDIATE 'DROP SEQUENCE sq_errores';
    EXCEPTION
        WHEN OTHERS THEN
            NULL; -- Ignorar si la secuencia no existe aún
    END;
    EXECUTE IMMEDIATE 'CREATE SEQUENCE sq_errores START WITH 1 INCREMENT BY 1';

    -- Procesamiento de los profesionales
    FOR rec_profesional IN cur_profesionales LOOP
    
        -- 1. Selección separada para obtener la cantidad de asesorías y total de honorarios
        -- Se filtra explícitamente por el periodo indicado en la variable BIND
        SELECT COUNT(*), NVL(SUM(honorario), 0)
        INTO v_nro_asesorias, v_total_honorarios
        FROM asesoria
        WHERE numrun_prof = rec_profesional.numrun_prof
          AND TO_CHAR(inicio_asesoria, 'MMYYYY') = :b_periodo;

        -- Procesar solo si el profesional tiene asesorías en el mes
        IF v_nro_asesorias > 0 THEN
            
            -- Reinicio de montos de asignación para el cálculo seguro
            v_asig_movilizacion := 0;
            v_asig_contrato     := 0;
            v_asig_profesion    := 0;
            
            -- Obtención del nombre de la comuna (SELECT por separado)
            SELECT nom_comuna INTO v_nom_comuna
            FROM comuna
            WHERE cod_comuna = rec_profesional.cod_comuna;

            -- Cálculo de Asignación por Movilización Extra (Uso del VARRAY)
            IF v_nom_comuna = 'Santiago' AND v_total_honorarios < 350000 THEN
                v_asig_movilizacion := v_total_honorarios * (v_porc_movilizacion(1) / 100);
            ELSIF v_nom_comuna = 'Ñuñoa' THEN
                v_asig_movilizacion := v_total_honorarios * (v_porc_movilizacion(2) / 100);
            ELSIF v_nom_comuna = 'La Reina' AND v_total_honorarios < 400000 THEN
                v_asig_movilizacion := v_total_honorarios * (v_porc_movilizacion(3) / 100);
            ELSIF v_nom_comuna = 'La Florida' AND v_total_honorarios < 800000 THEN
                v_asig_movilizacion := v_total_honorarios * (v_porc_movilizacion(4) / 100);
            ELSIF v_nom_comuna = 'Macul' AND v_total_honorarios < 680000 THEN
                v_asig_movilizacion := v_total_honorarios * (v_porc_movilizacion(5) / 100);
            END IF;

            -- Cálculo de Asignación por Tipo de Contrato (SELECT por separado)
            SELECT incentivo INTO v_porc_contrato
            FROM tipo_contrato
            WHERE cod_tpcontrato = rec_profesional.cod_tpcontrato;
            
            v_asig_contrato := v_total_honorarios * (v_porc_contrato / 100);

            -- Cálculo de Asignación por Profesión mediante bloque anidado
            BEGIN
                -- SELECT por separado del porcentaje asociado a la profesión
                SELECT asignacion INTO v_porc_profesion
                FROM porcentaje_profesion
                WHERE cod_profesion = rec_profesional.cod_profesion;
            EXCEPTION
                WHEN OTHERS THEN
                    -- Se controla CUALQUIER error de Oracle asignando cero y logueando el error
                    v_porc_profesion := 0;
                    INSERT INTO errores_proceso (error_id, mensaje_error_oracle, mensaje_error_usr)
                    VALUES (sq_errores.NEXTVAL, SQLERRM, 'Error al recuperar porcentaje de profesión. RUN: ' || rec_profesional.numrun_prof);
            END;
            
            -- Esta asignación se calcula respecto al sueldo del profesional
            v_asig_profesion := rec_profesional.sueldo * (v_porc_profesion / 100);

            -- Redondeo a valores enteros obligatorios
            v_asig_movilizacion := ROUND(v_asig_movilizacion);
            v_asig_contrato     := ROUND(v_asig_contrato);
            v_asig_profesion    := ROUND(v_asig_profesion);
            
            -- Total de asignaciones
            v_total_asignaciones := v_asig_movilizacion + v_asig_contrato + v_asig_profesion;

            -- Validación del tope máximo mediante excepción definida por el usuario
            BEGIN
                IF v_total_asignaciones > :b_limite THEN
                    RAISE ex_limite_excedido;
                END IF;
            EXCEPTION
                WHEN ex_limite_excedido THEN
                    -- Se inserta registro de auditoría de error
                    INSERT INTO errores_proceso (error_id, mensaje_error_oracle, mensaje_error_usr)
                    VALUES (sq_errores.NEXTVAL, NULL, 'Monto asignado (' || v_total_asignaciones || ') supera el límite. RUN: ' || rec_profesional.numrun_prof);
                    
                    -- Se reduce la asignación total al límite impuesto
                    v_total_asignaciones := :b_limite;
            END;

            -- Poblado de los datos en el RECORD antes de la inserción
            v_reg_detalle.mes_proceso              := TO_NUMBER(SUBSTR(:b_periodo, 1, 2));
            v_reg_detalle.anno_proceso             := TO_NUMBER(SUBSTR(:b_periodo, 3, 4));
            v_reg_detalle.run_profesional          := rec_profesional.numrun_prof || '-' || rec_profesional.dvrun_prof;
            v_reg_detalle.nombre_profesional       := rec_profesional.nombre || ' ' || rec_profesional.appaterno || ' ' || rec_profesional.apmaterno;
            v_reg_detalle.profesion                := rec_profesional.nombre_profesion;
            v_reg_detalle.nro_asesorias            := v_nro_asesorias;
            v_reg_detalle.monto_honorarios         := v_total_honorarios;
            v_reg_detalle.monto_movil_extra        := v_asig_movilizacion;
            v_reg_detalle.monto_asig_tipocont      := v_asig_contrato;
            v_reg_detalle.monto_asig_profesion     := v_asig_profesion;
            v_reg_detalle.monto_total_asignaciones := v_total_asignaciones;

            -- Inserción del registro en detalle de asignaciones utilizando sintaxis moderna ROWTYPE
            INSERT INTO detalle_asignacion_mes VALUES v_reg_detalle;

        END IF;
    END LOOP;

    -- Generación del reporte resumen a partir de los datos procesados en detalle_asignacion_mes
    -- Se agrupa por año-mes y profesión de acuerdo al esquema
    INSERT INTO resumen_mes_profesion (
        anno_mes_proceso, profesion, total_asesorias, monto_total_honorarios, 
        monto_total_movil_extra, monto_total_asig_tipocont, monto_total_asig_prof, monto_total_asignaciones
    )
    SELECT 
        TO_NUMBER(:b_periodo), profesion, SUM(nro_asesorias), SUM(monto_honorarios),
        SUM(monto_movil_extra), SUM(monto_asig_tipocont), SUM(monto_asig_profesion), SUM(monto_total_asignaciones)
    FROM detalle_asignacion_mes
    GROUP BY profesion
    ORDER BY profesion ASC;

    -- Confirmación de todas las transacciones generadas en el proceso
    COMMIT;

EXCEPTION
    WHEN OTHERS THEN
        ROLLBACK;
        DBMS_OUTPUT.PUT_LINE('Error grave no controlado: ' || SQLCODE || ' - ' || SQLERRM);
END;
/
