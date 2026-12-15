package usc.enser.CatchThemAll.service.interfaces;

import usc.enser.CatchThemAll.persistence.entities.Captures;

import java.util.UUID;

public interface IScoreService {

    /**
     * Persiste y puntua la captura si es la primera de ese usuario y famoso.
     * Devuelve si fue asi; una repeticion no guarda nada.
     */
    boolean finishFuture(String name, double similarity, UUID id, Captures capture);

}
