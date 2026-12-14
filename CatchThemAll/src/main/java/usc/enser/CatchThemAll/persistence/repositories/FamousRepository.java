package usc.enser.CatchThemAll.persistence.repositories;

import java.util.Optional;
import java.util.UUID;

import org.springframework.data.domain.Page;
import org.springframework.data.domain.Pageable;
import org.springframework.data.jpa.repository.JpaRepository;

import usc.enser.CatchThemAll.enums.FamousCategories;
import usc.enser.CatchThemAll.enums.FamousTypes;
import usc.enser.CatchThemAll.persistence.entities.Famous;


public interface FamousRepository extends JpaRepository<Famous, UUID>{

    Optional<Famous> findByName(String name);

    Page<Famous> findAllByOrderByPokedexNumberAsc(Pageable pageable);

    Page<Famous> findByTypeAndCategoryOrderByPokedexNumberAsc(FamousTypes type, FamousCategories category, Pageable pageable);

    Page<Famous> findByTypeOrderByPokedexNumberAsc(FamousTypes type, Pageable pageable);

    Page<Famous> findByCategoryOrderByPokedexNumberAsc(FamousCategories category, Pageable pageable);

}
